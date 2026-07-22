# Editing Cheatsheet: nano vs vim (CKA speedrun)

Side-by-side reference for the two things that eat exam time: getting text onto
the clipboard/paste buffer and moving it, and fixing indentation (YAML is
whitespace-sensitive, so this comes up constantly). Written for the jump from
nano (familiar) to vim (exam default — most base images don't ship anything
else, and `vi`/`vim` is what you'll get on a bastion or a broken pod's node).

Exam context: you'll mostly be editing YAML manifests, either freshly generated
with `kubectl create ... --dry-run=client -o yaml > pod.yaml` or live objects
via `kubectl edit`. `kubectl edit` opens whatever `$EDITOR`/`$KUBE_EDITOR` is
set to — default is usually vi. Set `export KUBE_EDITOR=nano` early in the exam
if you want nano there instead, but vim is worth learning because it's also
what you get when you `crictl exec` or SSH into a broken node with nothing else
installed.

---

## Mode model (the one real conceptual difference)

nano has no modes — you're always typing directly into the buffer, and every
keybinding is a `Ctrl` (or `Meta`) chord shown on the bottom bar.

vim has modes. This is the whole learning curve in one paragraph:

- **Normal mode** — default on open. Keys are commands, not text (`x` deletes a
  char, it doesn't type an x). This is where you navigate, cut, copy, paste,
  indent.
- **Insert mode** — where typing actually inserts text. Enter with `i`, `a`,
  `o`, etc. Exit with `Esc` back to normal.
- **Visual mode** — select text (character/line/block) to act on it. Enter
  with `v`, `V`, or `Ctrl-v` from normal mode.
- **Command-line mode** — `:` commands (`:w`, `:q`, `:%s/.../.../g`). Also
  entered from normal mode.

If you're ever unsure what mode you're in, hit `Esc` — it always drops you
back to normal mode, harmlessly.

---

## Clipboard: copy / cut / paste

| Action | nano | vim |
|---|---|---|
| Copy (yank) current line | `Alt-6` (copies line to cut buffer) | `yy` (normal mode) |
| Copy N lines | select then `Alt-6`, or repeat | `3yy` — yanks 3 lines |
| Copy a selection | `Alt-A` to start select, move cursor, `Alt-6` | `v` then move, then `y` |
| Copy whole file | `Ctrl-\|` "Go To Line", or just select-all in some builds | `:%y` or `ggVGy` |
| Cut current line | `Ctrl-K` | `dd` |
| Cut N lines | `Ctrl-K` repeated, or select first | `3dd` — cuts 3 lines |
| Cut a selection | `Alt-A` to mark, move, `Ctrl-K` | `v` then move, then `d` |
| Paste | `Ctrl-U` | `p` (paste after cursor/line) or `P` (paste before) |
| Paste from system clipboard (outside a copy-paste-into-terminal scenario) | terminal-dependent; usually just paste normally | `"+p` if `+clipboard` is compiled in — check with `vim --version \| grep clipboard`; often **not** available on minimal exam images, in which case use `:set paste` first (see below) |

### The `kubectl edit` / SSH paste trap (read this one)

When you paste multi-line YAML into vim over SSH or into a terminal without
bracketed-paste support, vim's `autoindent` re-indents every line as it comes
in, which mangles YAML structure fast. Before pasting from your local
clipboard into a `vi`/`vim` session on a remote host:

```
:set paste
```

Then enter insert mode (`i`) and paste. Turn it back off afterward with
`:set nopaste` before you keep typing normally, since paste mode also disables
auto-indent-on-type. nano doesn't have this problem — it never auto-reindents.

---

## Indentation (the YAML-critical part)

| Action | nano | vim |
|---|---|---|
| Indent current line | select line, `Tab` | `>>` (normal mode) |
| Indent N lines | select block, `Tab` | `3>>`, or select in visual mode then `>` |
| Un-indent (outdent) | select line, `Shift-Tab` | `<<` (or `3<<`, or visual + `<`) |
| Indent a visual selection | select with `Alt-A` + move, then `Tab` | `V` (line-select) then move, then `>` — repeat `.` to re-apply |
| Set indent width | `Ctrl-]`? no native remap easily; check `nanorc` — usually 4 or 8 by default (`set tabsize N` in `~/.nanorc`) | `:set shiftwidth=2 tabstop=2 expandtab` — **do this at the top of every vim session before editing YAML**, since Kubernetes YAML is 2-space and vim's raw default is often 8-wide tabs |
| Auto re-indent whole file | not built in | `gg=G` (uses vim's indent rules — inconsistent for YAML, prefer manual `>>`/`<<`) |
| Repeat last indent command | n/a | `.` (dot-repeat — huge time saver: indent one line, then just mash `.` on the rest) |

Quick vim YAML setup, either as a one-liner once you're in, or better, in
`~/.vimrc` before the exam starts (if the exam environment lets you touch
dotfiles — check the handbook, this varies by delivery):

```vim
set tabstop=2 shiftwidth=2 expandtab
```

---

## Navigation basics (nano muscle memory → vim equivalent)

| Action | nano | vim |
|---|---|---|
| Start / end of line | `Ctrl-A` / `Ctrl-E` | `0` / `$` |
| Start / end of file | `Ctrl-\|` then Enter for line, or `Alt-\` | `gg` / `G` |
| Go to line N | `Ctrl-_` then type N | `:N` (e.g. `:42`) |
| Page down / up | `Ctrl-V` / `Ctrl-Y` | `Ctrl-F` / `Ctrl-B` |
| Find | `Ctrl-W` | `/pattern` then `Enter`, `n` for next match |
| Find and replace | `Ctrl-\` | `:%s/old/new/g` (add trailing `c` to confirm each: `:%s/old/new/gc`) |
| Undo / redo | `Ctrl-U` — wait, that's paste in nano's default map; undo is `Alt-U`, redo `Alt-E` | `u` / `Ctrl-r` |
| Save | `Ctrl-O`, `Enter` | `:w` |
| Save and quit | `Ctrl-O`, `Enter`, `Ctrl-X` | `:wq` or `ZZ` |
| Quit without saving | `Ctrl-X`, then `N` at the save prompt | `:q!` |

---

## Suggested drill before exam day

1. Generate a throwaway pod manifest: `kubectl run test --image=nginx --dry-run=client -o yaml > /tmp/test.yaml`
2. Open it in vim, run `:set tabstop=2 shiftwidth=2 expandtab`.
3. Practice: `yy` a line, `p` paste it, `dd` delete it back out.
4. Practice: select a block of `spec:` children with `V` + arrows, `>` to
   indent, `.` to repeat on the next block.
5. Break the indentation on purpose, then fix it with `<<`/`>>` until
   `kubectl apply -f /tmp/test.yaml --dry-run=server` stops complaining.

Once `yy`/`dd`/`p` and `>>`/`<<` are reflexes, you're covering the two things
that actually cost time on the exam — everything else in vim you can look up
mid-exam if the `vimtutor` intro isn't fresh.
