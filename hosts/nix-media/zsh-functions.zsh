# unrarall — extract every archive set in the current directory.
#   unrarall                   extract, then (after a y/N) delete the verified sets
#   unrarall -d, --delete      same, but verified sets go without asking
#   unrarall -b, --background  extract detached (survives logout), no prompts:
#                              log ~/.local/state/unrarall/last.log; a set that
#                              needs a password is left for a foreground run,
#                              nothing is deleted unless -d is given too
# Nothing is deleted unless every file stored in the set is on disk with the
# exact size (_unrar_verified). Failed, unverified and still-downloading sets
# (.aria2 control files) are never deleted.
unrarall() {
    emulate -L zsh
    setopt local_options null_glob extended_glob
    local delete=0 background=0
    while (( $# )) && [[ $1 == -* ]]; do
        case "$1" in
            -d|--delete) delete=1 ;;
            -b|--background) background=1 ;;
            -h|--help)
                print "usage: unrarall [-d] [-b]   (run inside the folder holding the archives)"
                print "  -d, --delete      delete verified archive sets without asking"
                print "  -b, --background  extract detached, no prompts, log in ~/.local/state/unrarall/last.log"
                return 0
                ;;
            *) print -u2 "unrarall: unknown option: $1"; return 2 ;;
        esac
        shift
    done
    if (( $# )); then
        print -u2 "unrarall: takes no file arguments — run it inside the folder"
        return 2
    fi
    local state="${XDG_STATE_HOME:-$HOME/.local/state}/unrarall"
    local pidfile="$state/pid"
    if [[ -r $pidfile ]] && kill -0 "$(<$pidfile)" 2>/dev/null; then
        print -u2 "unrarall: a background run is still active (pid $(<$pidfile)) — log: $state/last.log"
        return 1
    fi
    if (( background )); then
        mkdir -p -m 700 -- "$state"
        # The subshell records its OWN pid: written and removed in the same
        # process, so no stale file and no race with a fast run. ($sysparams
        # would need zmodload zsh/system, which not every interactive shell
        # has loaded — an empty pid would silently disable the guard.)
        (
            read -r pid _ < /proc/self/stat
            print -r -- "$pid" > "$pidfile"
            _unrarall_run 1
            rm -f -- "$pidfile"
        ) > "$state/last.log" 2>&1 < /dev/null &!
        print "unrarall: running in the background — log: $state/last.log"
        return 0
    fi
    _unrarall_run 0
}

# Key grouping the members of one set: the name minus its numeric tail.
#   foo.part12.rar → foo · foo012.rar → foo · foo.r07 → foo · foo.rar → foo
_unrar_set_key() {
    local n="${1%.aria2}"
    n="${n%.*}"
    if [[ $n =~ '^(.*)\.part[0-9]+$' ]]; then REPLY="${match[1]}"
    elif [[ $n =~ '^(.*)\.[a-z][0-9]+$' ]]; then REPLY="${match[1]}"
    elif [[ $n =~ '^(.*[^0-9])[0-9]+$' ]]; then REPLY="${match[1]}"
    else REPLY="$n"
    fi
}

# 0 iff EVERY file stored in the archive set exists with the exact size —
# the independent check before any delete, and the "already extracted" test.
# Parses `unrar vt` (Name/Type/Size lines). Anything unexpected fails the
# check: a parse problem can only ever KEEP archives. $2 = password (optional).
_unrar_verified() {
    emulate -L zsh
    setopt local_options extended_glob
    local parg="-p-"
    [[ -n ${2-} ]] && parg="-p$2"
    local -a out
    out=( ${(f)"$(unrar vt $parg -- "$1" 2>/dev/null)"} ) || return 1
    out+=( "Name: " )                       # sentinel: flushes the last entry
    local line name="" size="" isdir=0 checked=0
    for line in "${out[@]}"; do
        case "${line##[[:space:]]#}" in
            Name:*)
                if (( ! isdir )) && [[ -n $name ]]; then
                    name="${name//\\//}"
                    [[ -f $name && "$(stat -c %s -- "$name" 2>/dev/null)" == "$size" ]] || return 1
                    (( ++checked ))
                fi
                name="${${line##[[:space:]]#}#Name: }"
                size="" isdir=0 ;;
            Type:*) [[ "${${line##[[:space:]]#}#Type: }" == Directory* ]] && isdir=1 ;;
            Size:*) size="${${line##[[:space:]]#}#Size: }" ;;
        esac
    done
    (( checked > 0 ))
}

_unrarall_run() {
    emulate -L zsh
    setopt local_options null_glob extended_glob
    local bg="$1"
    local file base target
    local -A seen_multi inflight_keys
    local -a files files_to_fix todo already ok_roots failed inflight needpass
    local -a padded_skipped

    # In-flight index from aria2c's control files, ARCHIVE volumes only (a
    # media-file control file must not mark an archive set), keyed per set.
    for file in *.rar.aria2 *.r[0-9][0-9].aria2; do
        _unrar_set_key "$file"
        inflight_keys[$REPLY]=1
    done

    # Normalize names like foo.part001.rar -> foo.part1.rar. A set still
    # downloading keeps its names — renaming a part aria2c still writes
    # would orphan its control file (normalised on a later run instead).
    files_to_fix=( *.part0##<->.rar )
    for file in "${files_to_fix[@]}"; do
        if [[ $file =~ '^(.*)\.part0+([1-9][0-9]*)\.rar$' ]]; then
            base="${match[1]}"
            target="${base}.part${match[2]}.rar"
            _unrar_set_key "$file"
            [[ -n ${inflight_keys[$REPLY]-} ]] && continue
            if [[ -e $target ]]; then
                print -u2 "Skipping rename due to collision: $file -> $target"
                padded_skipped+=( "$file" )
                continue
            fi
            mv -- "$file" "$target" || {
                print -u2 "Rename failed, skipping: $file -> $target"
                padded_skipped+=( "$file" )
            }
        fi
    done

    # Roots: .part1.rar, old-style name01.rar (needs name02.rar and a digit
    # or separator before the 01 — never "ShowE01.rar"), then standalone.
    files=( *.part1.rar )
    for file in "${files[@]}"; do seen_multi[${file%.part1.rar}]=1; done
    for file in *01.rar; do
        [[ $file == *.part01.rar ]] && continue   # handled via part normalisation
        base="${file%01.rar}"
        [[ $base =~ '[0-9._-]$' ]] || continue    # guard: must end in digit or separator
        [[ -e "${base}02.rar" ]] || continue      # lone file – let standalone handle it
        seen_multi[$base]=1
        files+=( "$file" )
    done
    for file in *.rar; do
        [[ $file == *.part<->.rar ]] && continue
        base="${file%.rar}"
        [[ -n ${seen_multi[$base]} ]] && continue
        # Skip non-root parts of old-style numeric sets (e.g. name02.rar)
        if [[ $base =~ '^(.*[^0-9])([0-9]+)$' ]]; then
            [[ -n ${seen_multi[${match[1]}]} ]] && continue
        fi
        files+=( "$file" )
    done
    for file in "${files[@]}"; do
        _unrar_set_key "$file"
        if [[ -n ${inflight_keys[$REPLY]-} ]]; then
            inflight+=( "$file" )
        else
            todo+=( "$file" )
        fi
    done
    if (( ! ${#todo} )); then
        print "No archives here."
        if (( ${#inflight} )); then
            print "Still downloading (left alone):"
            print -l -- "${inflight[@]}"
        fi
        print -r -- "unrarall: ✓ extracted 0 · ✓ already complete 0 · ✗ failed 0 · ⏳ still downloading ${#inflight}"
        return 0
    fi

    # Extraction IS the password probe (2026-11-18 revision): the -p-
    # attempt extracts unencrypted sets in one pass — unencrypted archives
    # ignore the empty password entirely. Only a set that FAILS the empty-
    # password attempt (encryption, or corruption which the retry reports
    # properly) triggers the one-time password prompt + single retry.
    # </dev/null keeps any unrar-side query from ever hanging the run.
    local rarpass="" prompted=0 rc
    for file in "${todo[@]}"; do
        if _unrar_verified "$file"; then
            already+=( "$file" )
            continue
        fi
        print "── Extracting: $file"
        unrar x -o+ -p- -- "$file" </dev/null
        rc=$?
        if (( rc != 0 )); then
            if (( ! prompted )); then
                if (( bg )); then
                    needpass+=( "$file" )
                    print "Left for a foreground run (password needed or damaged): $file"
                    continue
                fi
                print -u2 -n "Enter password (leave empty if none): "
                read -rs rarpass
                print -u2
                prompted=1
            fi
            if [[ -n $rarpass ]]; then
                unrar x -o+ "-p$rarpass" -- "$file" </dev/null
                rc=$?
            else
                rc=1
            fi
        fi
        if (( rc == 0 )); then
            ok_roots+=( "$file" )
        else
            failed+=( "$file" )
            print -u2 "Failed: $file"
        fi
    done

    # Delete step: verify first (independent name+size check), ask unless -d.
    local -a verified unverified victims
    for file in "${ok_roots[@]}" "${already[@]}"; do
        if _unrar_verified "$file" "$rarpass"; then
            verified+=( "$file" )
        else
            unverified+=( "$file" )
        fi
    done
    for file in "${verified[@]}"; do
        # Same classification as the root collection above: a standalone
        # "Show.E01.rar" must NOT pass as an old-style volume root — its
        # volume glob would sweep the sibling episodes' (unverified) archives.
        if [[ $file == *.part1.rar ]]; then
            base="${file%.part1.rar}"; victims+=( "$base".part<->.rar(N) )
        elif [[ $file == *01.rar && -n ${seen_multi[${file%01.rar}]-} ]]; then
            base="${file%01.rar}";     victims+=( "$base"[0-9]##.rar(N) )
        else
            base="${file%.rar}";       victims+=( "$file" "$base".[r-z][0-9][0-9](N) )
        fi
    done
    local deleted=0 size="" do_delete=$delete reply
    if (( ${#victims} )); then
        size=$(du -ch -- "${victims[@]}" | tail -n 1 | cut -f1)
        if (( ! delete )); then
            if (( bg )); then
                print "Archives kept (background run without -d)."
            else
                print ""
                print "Verified sets — every stored file is on disk with the exact size:"
                for file in "${verified[@]}"; do print "  ✓ $file"; done
                for file in "${unverified[@]}"; do print "  ⚠ kept, NOT verified: $file"; done
                if read -r "reply?Delete these ${#verified} archive set(s) ($size)? [y/N] "; then
                    [[ $reply == [yY] ]] && do_delete=1
                fi
                print ""
            fi
        fi
        if (( do_delete )); then
            rm -f -- "${victims[@]}"
            deleted=${#verified}
            # Only folders that held deleted archives — never arbitrary
            # empty dirs such as kinder/. Reverse-lexical sort = children
            # before parents, so nested sets empty out too (rmdir fails
            # harmlessly on anything still non-empty).
            local -a dirs
            for file in "${victims[@]}"; do
                base="${file:h}"
                while [[ $base != . ]]; do dirs+=( "$base" ); base="${base:h}"; done
            done
            for file in "${(Ou)dirs[@]}"; do rmdir -- "$file" 2>/dev/null; done
        fi
    fi
    print ""
    print -r -- "unrarall: ✓ extracted ${#ok_roots} · ✓ already complete ${#already} · ✗ failed ${#failed} · ⏳ still downloading ${#inflight}${deleted:+ · deleted $deleted set(s) ($size)}"
    (( ${#failed} + ${#needpass} == 0 ))
}

# aria — links.txt (downloads top level) is an inbox: aria takes it and
# keeps a private copy until a batch finished without errors — that run
# deletes the copy and the session. Links carry account tokens, so they
# must not outlive their batch on disk. A failed or stopped run keeps
# both; the next `aria` retries.
#   aria        session leftovers (unfinished/failed) + links.txt → the lane;
#               detached (survives logout); one ntfy when the batch ends
#   aria stop   graceful stop — nothing is lost, the next `aria` resumes
#   aria log    last 40 log lines (progress, errors, final results)
aria() {
  emulate -L zsh
  setopt local_options null_glob extended_glob
  local links_file="/mnt/storage/downloads/links.txt" lane="@mediaLane@"
  local state="${XDG_STATE_HOME:-$HOME/.local/state}/aria"
  local log="$state/aria2.log" session="$state/session" input="$state/input.txt"
  case "${1-}" in
    log)
      [[ -r $log ]] || { print -u2 "aria: no log yet ($log)"; return 1 }
      tail -n 40 -- "$log"; return $? ;;
    stop)
      pgrep -x aria2c >/dev/null || { print -u2 "aria: not running"; return 1 }
      pkill -TERM -x aria2c
      print "aria: stopping gracefully — interrupted files resume on the next aria"
      return 0 ;;
    -h|--help)
      print "usage: aria [start] | aria stop | aria log — stuck links: rm $session"
      return 0 ;;
    ""|start) ;;
    *) print -u2 "aria: unknown argument '$1' — use: aria | aria stop | aria log"; return 2 ;;
  esac
  if pgrep -x aria2c >/dev/null; then
    print -u2 "aria: a batch is already running (pid $(pgrep -x aria2c | paste -sd, -)) — nothing started"
    print -u2 "aria: links.txt is picked up by the next start · progress: aria log"
    return 1
  fi
  mkdir -p -m 700 -- "$state"; chmod 700 -- "$state"; mkdir -p -- "$lane"
  local taken=""
  if [[ -f $links_file ]]; then
    taken="$state/links-$(date +%Y%m%d-%H%M%S).txt"
    mv -- "$links_file" "$taken" || { print -u2 "aria: cannot move $links_file"; return 1 }
    chmod 600 -- "$taken"
  fi
  if [[ ! -s $session && -z $taken ]]; then
    print "aria: nothing to do — no $links_file and nothing left from an earlier batch"
    [[ -r $state/last ]] && print -r -- "aria: last batch: $(<$state/last)"
    return 0
  fi
  # ONE private copy; aria2 maintains the session list (unfinished + failed
  # items) itself — the archived links are only its crash-recovery twin.
  : > "$input"; chmod 600 -- "$input"
  [[ -s $session ]] && cat -- "$session" >> "$input"
  [[ -n $taken ]] && cat -- "$taken" >> "$input"
  # One item per column-0 line; session entries carry indented option lines.
  local n_links; n_links=$(grep -c -E '^[^[:space:]]' -- "$input")
  print "aria: starting — $n_links item(s) → $lane (progress: aria log · stop: aria stop · one ntfy at the end)"
  # Disowned (&!): survives logout; aria2c's console output lands in the
  # log, and the trailing block summarizes + pushes one ntfy at the end.
  (
    command aria2c \
      -i "$input" \
      -d "$lane" \
      -j 2 \
      -x 8 \
      -s 8 \
      --user-agent='Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Safari/537.36' \
      --header='Accept-Language: en-US,en;q=0.9' \
      --file-allocation=falloc \
      --enable-mmap=true \
      --no-netrc=true \
      --no-conf=true \
      --check-certificate=true \
      --min-tls-version=TLSv1.2 \
      --auto-file-renaming=false \
      --allow-overwrite=false \
      --follow-torrent=false \
      --follow-metalink=false \
      --max-tries=20 \
      --retry-wait=15 \
      --summary-interval=30 \
      --save-session="$session" \
      > "$log" 2>&1 < /dev/null
    local rc=$?
    print -r -- "--- aria2c exited rc=$rc at $(date '+%Y-%m-%d %H:%M:%S') ---" >> "$log"
    local ok err left msg
    ok=$(grep -c -E '\|OK +\|' "$log")
    err=$(grep -c -E '\|ERR +\|' "$log")
    left=$(print -rl -- "$lane"/**/*.aria2(N) | grep -c .)
    rm -f -- "$input"
    # rc 13 = file already existed: a re-fed link for something the lane
    # already has. Nothing is pending — prune like a clean finish instead
    # of retrying a link that can never succeed again.
    if (( rc == 0 )); then
      rm -f -- "$state"/links-*.txt(N) "$session"
      msg="finished — $ok ok"
    elif (( rc == 13 )); then
      rm -f -- "$state"/links-*.txt(N) "$session"
      msg="finished — $ok ok, $err link(s) already complete"
    elif (( rc == 7 )); then
      msg="stopped — $ok ok, $left unfinished (resume: aria)"
    else
      msg="ended with errors — $ok ok, $err failed, $left unfinished (links kept, retried by the next aria)"
    fi
    print -r -- "$msg" > "$state/last"
    if command -v ntfy-send >/dev/null 2>&1; then
      ntfy-send default inbox_tray "aria" "$msg"
    fi
  ) &!
  sleep 0.7   # an instant exit (bad option) would otherwise be silent
  if ! pgrep -x aria2c >/dev/null; then
    print -u2 "aria: aria2c exited immediately — last log lines:"
    tail -n 5 -- "$log" >&2
    return 1
  fi
  print "aria: running in the background"
}

# Self-heal for stuck SGR mouse reporting: a mouse-capable TUI that exits
# ungracefully (ox, btop, nvim, crossterm tools — over SSH) can leave the
# pane in modes 1003+1006; every cursor move then injects ESC[<35;x;yM
# bytes that zsh executes as commands ("command not found: 35;53;37M...").
# Reset at every interactive prompt so a stuck pane clears itself; no-op
# in clean panes.
_reset_mouse_modes() { printf '\e[?1006l\e[?1003l\e[?1002l\e[?1000l' }
autoload -Uz add-zsh-hook
add-zsh-hook precmd _reset_mouse_modes
