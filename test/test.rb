#!/usr/bin/env ruby
# This file is part of shared.vim.
#
# shared.vim is free software: you can redistribute it and/or modify it under
# the terms of the GNU General Public License as published by the Free Software
# Foundation, either version 3 of the License, or (at your option) any later
# version.
#
# shared.vim is distributed in the hope that it will be useful, but WITHOUT ANY
# WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS FOR
# A PARTICULAR PURPOSE. See the GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License along with
# shared.vim (file LICENSE in the main directory). If not, see
# <http://www.gnu.org/licenses/>.

require_relative '../lib/shared_vim_core'
include SharedVimCore

ALPHA = %w[a b ä € x] + ["\n"]
def rnd_str(n) = Array.new(n) { ALPHA.sample }.join
def rnd_lines(n) = Array.new(n) { rnd_str(rand(0..4)).delete("\n") }
def doc(t) = t.lines.join("\n")

# A random edit of a client, the way Vim's listener reports it.
def rnd_edit(t, insert_only: false)
  n = t.lines.size - 1                     # buffer lines (model has a final "")
  a = rand(0..n)
  e = insert_only ? a : rand(a..[a + 2, n].min)
  old = t.lines[a...e]
  nl = rnd_lines(rand(0..2))
  if insert_only && a < n                  # insert some chars into one line
    l = t.lines[a].dup
    l.insert(rand(0..l.length), rnd_str(rand(1..3)).delete("\n"))
    return t.replace_op(a, a + 1, [l])
  end
  t.replace_op(a, e, insert_only ? nl.reject(&:empty?) : nl) || (old.empty? ? nil : nil)
end

# 1. line model
3000.times do
  t = Text.new(rnd_lines(rand(0..5)) + [''])
  before = doc(t)
  authors = t.authors.map(&:dup)
  a = rand(0..t.lines.size - 1)
  e = rand(a..t.lines.size - 1)
  nl = rnd_lines(rand(0..3))
  expect = (t.lines[0...a] + nl + t.lines[e..]).join("\n")
  op = t.replace_op(a, e, nl) or next
  inv, = t.apply(op, 7)
  raise "replace #{before.inspect} #{a}...#{e} #{nl.inspect}: #{doc(t).inspect}" unless doc(t) == expect
  raise 'length' unless t.length == expect.length
  raise 'authors shape' unless t.authors.zip(t.lines).all? { |a, l| a.sum { |_, n| n } <= l.length && Text.compact(a) == a }
  t.apply(inv, nil)
  raise "inverse: #{doc(t).inspect} != #{before.inspect}" unless doc(t) == before && t.authors == authors
end

# 1b. author runs match a per-char reference ("\n" has no author)
def flat(t)
  t.lines.each_with_index.flat_map do |l, i|
    a = t.authors[i].flat_map { |s, n| [s] * n }
    a += [nil] * (l.length - a.size)
    i == 0 ? a : [nil] + a
  end
end
1000.times do
  t = Text.new(rnd_lines(rand(0..5)) + [''])
  ref = flat(t)
  20.times do
    op = rnd_edit(t) or next
    slot = [nil, 0, 1, 2].sample
    pos = 0
    op.each do |c|
      if c.is_a?(String) then ref[pos, 0] = [slot] * c.length; pos += c.length
      elsif c > 0 then pos += c
      else ref[pos, -c] = []
      end
    end
    t.apply(op, slot)
    doc(t).each_char.with_index { |ch, i| ref[i] = nil if ch == "\n" }
    raise "runs: #{t.authors.inspect} vs #{ref.inspect}" unless flat(t) == ref && t.authors.all? { |a| Text.compact(a) == a }
  end
end

# Simulation: server rejects ops based on an old revision. Idle clients also
# send cursor positions and selections; spos/ssel are the server's.
def simulate(rounds, start, undo_by: nil)
  server = Text.new(start.dup)
  srev = 0
  spos = {}
  ssel = {}
  clients = Array.new(3) { |i| Doc.new(Text.new(start.dup), 0, i) }
  up = Array.new(3) { [] }
  down = Array.new(3) { [] }
  send = ->(i) { up[i] << [clients[i].rev, clients[i].pending.first] }
  want = [false] * 3
  send_cursor = lambda do |i|
    d = clients[i]
    want[i] = !d.pending.empty?
    up[i] << [:cursor, d.rev, [d.mine, d.mine_sel]] unless want[i]
  end
  step = lambda do |allow_edits, &edit|
    i = rand(3)
    case rand(3)
    when 0
      return unless allow_edits
      d = clients[i]
      idle = d.pending.empty?
      if rand(3) == 0
        d.mine = rand(0..d.text.length)
        d.mine_sel = rand(2) == 0 ? nil : [rand(0..d.mine), d.mine, rand(2) == 0]
        send_cursor.(i)
        return
      end
      edit.(i, d)
      send.(i) if idle && d.pending.any?
    when 1
      return if up[i].empty?
      rev, op, pos = up[i].shift
      if rev == :cursor
        if op == srev
          spos[i], sel = pos
          sel ? ssel[i] = sel : ssel.delete(i)
          3.times { |j| down[j] << [:cursor, i, *pos] unless j == i }
        else
          down[i] << [:cnack]
        end
      elsif rev == srev
        server.apply(op, i)
        srev += 1
        spos.transform_values! { |p| OT.xform_index(op, p) }
        ssel.transform_values! { |sel| Doc.move_sel(op, sel) }
        3.times { |j| down[j] << (j == i ? [:ack] : [:op, op, i]) }
      else
        down[i] << [:nack]
      end
    when 2
      return if down[i].empty?
      m = down[i].shift
      d = clients[i]
      case m[0]
      when :ack
        send.(i) if d.ack
        send_cursor.(i) if want[i]
      when :nack then send.(i) if d.nack
      when :cnack then send_cursor.(i)
      when :cursor then d.cursor(m[1], m[2], m[3])
      else d.remote(m[1], m[2])
      end
    end
  end
  drain = -> { step.(false) {} until up.all?(&:empty?) && down.all?(&:empty?) }
  rounds.times { step.(true) { |i, d| yield(i, d) } }
  drain.()
  if undo_by
    d = clients[undo_by]
    idle = d.pending.empty?
    true while d.undo![0]
    send.(undo_by) if idle && d.pending.any?
    drain.()
  end
  [server, clients, spos, ssel]
end

# 2. convergence of 3 clients, random message delays
300.times do |round|
  server, clients, spos, ssel = simulate(60, rnd_lines(rand(0..4)) + ['']) do |_, d|
    d.own(rnd_edit(d.text), rand(1000))
  end
  clients.each_with_index do |c, i|
    raise "round #{round}: client #{i} #{doc(c.text).inspect} != #{doc(server).inspect}" unless doc(c.text) == doc(server)
    raise "round #{round}: client #{i} authors differ" unless c.text.authors == server.authors
    raise "round #{round}: client #{i} cursors #{c.cursors} != #{spos}" unless c.cursors == spos.reject { |k, _| k == i }
    raise "round #{round}: client #{i} selections #{c.sels} != #{ssel}" unless c.sels == ssel.reject { |k, _| k == i }
  end
end

# 3. undoing all of client 0's inserts removes exactly its text
300.times do |round|
  start = rnd_lines(rand(1..4)) + ['']
  server, clients = simulate(60, start, undo_by: 0) do |i, d|
    d.own(rnd_edit(d.text, insert_only: i == 0), "k#{rand(1000)}")
  end
  clients.each { |c| raise "undo round #{round}: diverged" unless doc(c.text) == doc(server) }
  raise "undo round #{round}: client 0 text left" if server.authors.any? { |a| a.any? { |s, _| s == 0 } }
end

# 3b. same with mixed edits: still converges
300.times do |round|
  server, clients = simulate(60, rnd_lines(rand(1..4)) + [''], undo_by: 0) do |_, d|
    d.own(rnd_edit(d.text), "k#{rand(1000)}")
  end
  clients.each { |c| raise "mixed undo round #{round}: diverged" unless doc(c.text) == doc(server) && c.text.authors == server.authors }
end

# 4. alone, undo restores the start exactly (nothing dropped)
300.times do |round|
  start = rnd_lines(rand(1..4)) + ['']
  d = Doc.new(Text.new(start.dup), 0, 0)
  20.times { |k| d.own(rnd_edit(d.text), k) }
  true while d.undo![0]
  raise "alone round #{round}: #{doc(d.text).inspect} != #{start.join("\n").inspect}" unless doc(d.text) == start.join("\n")
  true while d.undo!(true)[0]
  true while d.undo![0]
  raise "alone redo round #{round}" unless doc(d.text) == start.join("\n")
end

# 5. A edits, B deletes around it, A undoes
def pair(start)
  a = Doc.new(Text.new(start.dup), 0, 0)
  b = Doc.new(Text.new(start.dup), 0, 1)
  sync = ->(from, to) { to.remote(from.pending.first, from.slot); from.ack }
  [a, b, sync]
end
a, b, sync = pair(['x  y', ''])                 # A types foo, B deletes it
a.own(a.text.replace_op(0, 1, ['x foo y']), 1); sync.(a, b)
b.own(b.text.replace_op(0, 1, ['x  y']), 2); sync.(b, a)
done, skipped = a.undo!
raise 'case 1: expected a skipped group' unless done.nil? && skipped == 1
a, b, sync = pair(['foo bar baz', 'next', ''])  # A deletes bar, B deletes the line
a.own(a.text.replace_op(0, 1, ['foo  baz']), 1); sync.(a, b)
b.own(b.text.replace_op(0, 1, []), 2); sync.(b, a)
done, skipped = a.undo!
raise "case 3: #{doc(a.text).inspect}" unless done.nil? && skipped == 1 && doc(a.text) == "next\n"
a, b, sync = pair(['foo bar baz', ''])          # B deletes only " baz": keep the undo
a.own(a.text.replace_op(0, 1, ['foo  baz']), 1); sync.(a, b)
b.own(b.text.replace_op(0, 1, ['foo ']), 2); sync.(b, a)
a.undo!
raise "neighbour kept: #{doc(a.text).inspect}" unless doc(a.text) == "foo bar\n"

# 6. cursor mapping
raise 'xform' unless OT.xform_index([2, 'XY', 3], 3) == 5
raise 'xform' unless OT.xform_index([1, -2, 2], 2) == 1

# 7. file permissions of another user (nobody), from the mode bits
require 'tmpdir'
nobody = (Etc.getpwnam('nobody').uid rescue nil)
if nobody && nobody != Process.uid
  Dir.mktmpdir('shared-vim-test', '/tmp') do |dir|
    File.chmod(0o755, dir)
    f = File.join(dir, 'f')
    File.write(f, 'x')
    File.chmod(0o644, f)
    raise 'access: readable for others' unless Access.allowed?(nobody, f)
    File.chmod(0o600, f)
    raise 'access: private file' if Access.allowed?(nobody, f)
    raise 'access: own private file' unless Access.allowed?(Process.uid, f)
    raise 'access: new file in foreign dir' if Access.allowed?(nobody, File.join(dir, 'new'))
    File.chmod(0o777, dir)
    raise 'access: new file in open dir' unless Access.allowed?(nobody, File.join(dir, 'new'))
    File.chmod(0o644, f)
    File.chmod(0o700, dir)
    raise 'access: dir not searchable' if Access.allowed?(nobody, f)
    File.chmod(0o200, f)
    raise 'access: owner without read' if Access.allowed?(Process.uid, f)
  end
else
  puts 'skipped permission test (no user nobody)'
end

puts 'test ok'
