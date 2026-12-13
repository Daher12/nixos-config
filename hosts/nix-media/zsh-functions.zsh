# unrarall — extract every archive set in the current directory.
#   unrarall                   extract, then (after a y/N) delete the verified sets
#   unrarall -d, --delete      same, but verified sets go without asking (per set,
#                              right after its extraction — keeps peak disk low)
#   unrarall -b, --background  extract detached (survives logout), no prompts:
#                              log ~/.local/state/unrarall/last.log; a set that
#                              needs a password is left for a foreground run,
#                              nothing is deleted unless -d is given too
# Nothing is deleted unless every file stored in the set is on disk with the
# exact size (_unrar_verified) and the set's membership is proven: partN sets
# by naming, old-style numbered sets via unrar's own volume flag
# (`Details: …, volume 1`), standalones as themselves only. Failed, unverified,
# uncertain and still-downloading (.aria2 control files) sets are never deleted.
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
    if _aria_running "${XDG_STATE_HOME:-$HOME/.local/state}/aria"; then
        print -u2 "unrarall: warning — aria is still downloading; extraction competes for the same HDD head"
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
    local n="${(L)1}"     # keys are only ever compared against each other
    n="${n%.aria2}"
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
# Size+name only, no CRC re-read: unrar already verified CRCs during the
# extraction itself, and re-hashing gigabytes per set would double the I/O.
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
                    # Optional collection of the verified output files (caller
                    # declares `extracted_files` when it wants them) — used to
                    # sync the extracted output before the archives are rm'd.
                    (( ${+extracted_files} )) && extracted_files+=( "$name" )
                fi
                name="${${line##[[:space:]]#}#Name: }"
                size="" isdir=0 ;;
            Type:*) [[ "${${line##[[:space:]]#}#Type: }" == Directory* ]] && isdir=1 ;;
            Size:*) size="${${line##[[:space:]]#}#Size: }" ;;
        esac
    done
    (( checked > 0 ))
}

# Contiguous numbered volume run starting at the root: "$base"01.rar, 02, …
# until the first gap. Numbers are matched case-insensitively and the ACTUAL
# filenames are returned (they feed rm — a case-mismatched name would miss).
# Used both for exact delete membership (_unrar_victims) and for separating
# real set members from strays in the held-back report.
_unrar_contiguous() {
    emulate -L zsh
    setopt local_options null_glob extended_glob no_case_glob
    reply=()
    local base="$1" cand num n=1 t
    local -A have
    for cand in "$base"[0-9]##.rar(N); do
        num="${${(L)cand}#${(L)base}}"; num="${num%.rar}"
        have[$num]="$cand"
    done
    while t=$(printf '%02d' $n); [[ -n ${have[$t]-} ]]; do
        reply+=( "${have[$t]}" )
        (( ++n ))
    done
}

# Volumes belonging to one verified root → $reply (array). Membership must be
# proven, never globbed loosely: a failed or unrelated sibling whose name
# happens to share the prefix must survive (it was never extracted).
#   partN            → exact: foo.partN.rar naming is the membership
#   old-style num.   → confirmed sets only (unrar volume flag): the
#                      contiguous run from the root. Sets the flag probe
#                      could not confirm (encrypted) get NO victims at all.
#   standalone       → the file itself plus its .rNN continuation volumes.
_unrar_victims() {
    emulate -L zsh
    setopt local_options null_glob extended_glob no_case_glob
    reply=()
    local file="$1" base
    if [[ $file == (#i)*.part1.rar ]]; then
        base="${file%(#i).part1.rar}"
        reply=( "$base".part<->.rar(N) )
    elif [[ $file == (#i)*01.rar ]]; then
        base="${file%(#i)01.rar}"
        if [[ -n ${confirmed_sets[$base]-} ]]; then
            _unrar_contiguous "$base"
        elif [[ -n ${standalone_roots[$file]-} ]]; then
            reply=( "$file" )    # numbered standalone: only itself, never siblings
        fi                       # else: assumed/uncertain set → keep everything
    else
        reply=( "$file" "${file%(#i).rar}".[r-zR-Z][0-9][0-9](N) )
    fi
}

# Per-set immediate delete (only used with -d): verify this root, then sync +
# rm exactly its volumes right after extraction — lowers peak disk usage
# versus deleting after the whole batch. Caller-scope arrays (verified,
# unverified, deleted) via zsh dynamic scoping.
_unrar_set_delete() {
    emulate -L zsh
    setopt local_options null_glob extended_glob no_case_glob
    local f="$1"
    extracted_files=()
    if ! _unrar_verified "$f" "${2-}"; then
        unverified+=( "$f" )
        print -u2 "⚠ kept, NOT verified: $f"
        return 1
    fi
    verified+=( "$f" )
    # Flush the extracted OUTPUT files before the archives go — with mergerfs
    # the output may sit on a different branch than the archive, and a
    # filesystem-wide sync through FUSE is not something to lean on. `sync
    # -- file` does a plain per-file fsync, no syncfs involved.
    (( ${#extracted_files[@]} )) && sync -- "${extracted_files[@]}"
    _unrar_victims "$f"
    (( ${#reply[@]} )) || return 0
    rm -f -- "${reply[@]}"
    (( ++deleted ))
    return 0
}

_unrarall_run() {
    emulate -L zsh
    setopt local_options null_glob extended_glob no_case_glob
    local bg="$1"
    local file base target det ismember k
    local -A seen_multi inflight_keys confirmed_sets standalone_roots
    local -a files files_to_fix todo already ok_roots failed inflight needpass
    local -a verified unverified victims verified_out extracted_files heldback tmp
    local deleted=0 size="" do_delete reply

    # Extraction I/O is niced in background mode: the batch must not fight
    # foreground use for the HDD head (an empty array expands to nothing).
    # No ionice — the udev rule sets scheduler=none on these disks, which
    # ignores I/O priority entirely.
    local -a io_nice=()
    (( bg )) && io_nice=( nice -n 19 )

    # In-flight index from aria2c's control files, ARCHIVE volumes only (a
    # media-file control file must not mark an archive set), keyed per set.
    # [r-zR-Z]NN also catches the .s00-style continuation naming — note
    # no_case_glob folds literals but NOT character ranges, hence R-Z.
    for file in *.rar.aria2 *.[r-zR-Z][0-9][0-9].aria2; do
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
                continue
            fi
            mv -- "$file" "$target" || print -u2 "Rename failed, skipping: $file -> $target"
        fi
    done

    # Roots: .part1.rar, old-style name01.rar (needs name02.rar, a digit or
    # separator before the 01 — never "ShowE01.rar" — and unrar's own volume
    # flag), then standalone.
    files=( *.part1.rar )
    for file in "${files[@]}"; do seen_multi[${file%(#i).part1.rar}]=1; done
    for file in *01.rar; do
        [[ $file == (#i)*.part01.rar ]] && continue   # handled via part normalisation
        base="${file%(#i)01.rar}"
        [[ $base =~ '[0-9._-]$' ]] || continue    # guard: must end in digit or separator
        tmp=( "${base}02.rar"(N) )                # case-insensitive: UPPER sets too
        (( ${#tmp[@]} )) || continue              # lone file – let standalone handle it
        # The name shape alone is a guess: two numbered STANDALONE archives
        # (Show_01.rar + Show_02.rar = two episodes) look exactly like an
        # old-style volume set. unrar's own volume flag decides — a first
        # volume lists "Details: …, volume 1", a standalone archive carries
        # no volume marker (probed on unrar 7.23, 2026-12-13). A probe with
        # no Details line (encrypted/unreadable) keeps the set assumption
        # for EXTRACTION, but such an unproven set is never auto-deleted.
        det="$(unrar vt -p- -- "$file" 2>/dev/null | grep -m1 '^ *Details:')"
        if [[ $det == *volume* ]]; then
            seen_multi[$base]=1
            confirmed_sets[$base]=1
            files+=( "$file" )
        elif [[ -z $det ]]; then
            seen_multi[$base]=1
            files+=( "$file" )
        fi                                        # else: numbered standalone
    done
    for file in *.rar; do
        [[ $file == (#i)*.part<->.rar ]] && continue
        base="${file%.rar}"
        [[ -n ${seen_multi[$base]} ]] && continue
        # Skip non-root members of KNOWN sets: nameNN.rar where name is a
        # detected set key and NN is all digits (regex-free prefix match, so
        # "Olympics.2002.rar" matches key "Olympics.20" and "Show_02.rar"
        # matches "Show_"). Real members of a confirmed set are extracted
        # and deleted via their root (the contiguous run) and stay silent;
        # anything else held back is genuinely unhandled and gets listed.
        ismember=0
        for k in "${(k)seen_multi[@]}"; do
            if [[ $file == (#i)"$k"<->.rar ]]; then ismember=1; break; fi
        done
        if (( ismember )); then
            if [[ -n ${confirmed_sets[$k]-} ]]; then
                _unrar_contiguous "$k"
                (( ${reply[(Ie)$file]} )) || heldback+=( "$file" )
            elif (( ${files[(Ie)$file]} )); then
                :   # a root collected earlier — already handled
            else
                heldback+=( "$file" )
            fi
            continue
        fi
        files+=( "$file" )
        standalone_roots[$file]=1
    done
    if (( ${#heldback} )); then
        print "Left alone (look like members of a detected set but are outside its proven volume run — not extracted, not deleted):"
        for file in "${heldback[@]}"; do print "  $file"; done
    fi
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
    # ignore the empty password entirely. Only a failure with exit code 3
    # (CRC error) or 11 (wrong password — the two codes a password can fix;
    # probed on unrar 7.23) triggers the one-time password prompt + single
    # retry. Anything else (missing volume = 6, full disk, …) is a plain
    # failure — prompting there would only mislead.
    # </dev/null keeps any unrar-side query from ever hanging the run.
    local rarpass="" prompted=0 rc
    for file in "${todo[@]}"; do
        if _unrar_verified "$file"; then
            # "Already complete" is verified by name+size only (no CRC) —
            # never auto-deleted, not even with -d; interactive runs list
            # it in the y/N step instead.
            already+=( "$file" )
            continue
        fi
        print "── Extracting: $file"
        "${io_nice[@]}" unrar x -o+ -p- -idp -idc -- "$file" </dev/null
        rc=$?
        if (( rc == 3 || rc == 11 )); then
            if (( bg )); then
                needpass+=( "$file" )
                print "Left for a foreground run (password needed or damaged): $file"
                continue
            fi
            if (( ! prompted )); then
                print -u2 -n "Enter password (leave empty if none): "
                read -rs rarpass
                print -u2
                prompted=1
            fi
            if [[ -n $rarpass ]]; then
                "${io_nice[@]}" unrar x -o+ "-p$rarpass" -idp -idc -- "$file" </dev/null
                rc=$?
            else
                rc=1
            fi
        fi
        if (( rc == 0 )); then
            ok_roots+=( "$file" )
            (( delete )) && _unrar_set_delete "$file" "$rarpass"
        else
            failed+=( "$file" )
            print -u2 "Failed: $file"
        fi
    done

    # With -d the already-extracted sets were never deleted (no CRC proof) —
    # say so instead of letting them vanish silently from the accounting.
    if (( delete )) && (( ${#already[@]} )); then
        print "Already-extracted sets kept — not auto-deleted (size check only, no CRC):"
        for file in "${already[@]}"; do print "  ⚠ $file"; done
    fi

    # Delete step for interactive runs (with -d this already happened per
    # set, right after each extraction): verify first (independent name+size
    # check), ask, then sync + rm.
    if (( ! delete )) && (( ${#ok_roots[@]} + ${#already[@]} )); then
        verified_out=()
        for file in "${ok_roots[@]}" "${already[@]}"; do
            extracted_files=()
            if _unrar_verified "$file" "$rarpass"; then
                verified+=( "$file" )
                verified_out+=( "${extracted_files[@]}" )
            else
                unverified+=( "$file" )
            fi
        done
        for file in "${verified[@]}"; do
            _unrar_victims "$file"
            victims+=( "${reply[@]}" )
        done
        if (( ${#victims[@]} )); then
            size=$(du -ch -- "${victims[@]}" | tail -n 1 | cut -f1)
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
            if (( do_delete )); then
                (( ${#verified_out[@]} )) && sync -- "${verified_out[@]}"
                rm -f -- "${victims[@]}"
                deleted=${#verified}
            fi
        fi
    fi
    print ""
    print -r -- "unrarall: ✓ extracted ${#ok_roots} · ✓ already complete ${#already} · ✗ failed ${#failed} · ⏳ still downloading ${#inflight}${deleted:+ · deleted $deleted set(s)}${size:+ ($size)}"
    (( ${#failed} + ${#needpass} == 0 ))
}

# True iff the pidfile in $1 holds a live aria2c. /proc/<pid>/comm guards
# against a recycled pid; pkill/pgrep -x aria2c would also match unrelated
# aria2c processes (e.g. an RPC daemon).
_aria_running() {
    local p exe
    [[ -r "$1/pid" ]] || return 1
    p="$(<"$1/pid")"
    [[ -n $p && -r /proc/$p/comm ]] || return 1
    # comm covers a plain binary; the exe tail covers a wrapped one.
    [[ $(</proc/$p/comm) == aria2c ]] && return 0
    exe="$(readlink -- /proc/$p/exe 2>/dev/null)" || return 1
    [[ -n $exe && "${exe:t}" == aria2c ]]
}

# aria — links.txt (downloads top level) is an inbox: aria takes it and
# keeps a private copy until a batch finished without errors (or where the
# only error was an already-complete duplicate) — that run deletes the copy
# and the session. Links carry account tokens, so they must not outlive
# their batch on disk. A failed or stopped run keeps both; the next `aria`
# retries.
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
  # Failed links keep their query-string tokens (they are retried!) — those
  # tokens must not survive in the log, where ERROR/Exception lines and the
  # results table print the full URI. Query strings only; a token embedded
  # in the URL path would still show.
  local redact='s#(https?://[^?[:space:]]+)\?[^[:space:]]*#\1?<redacted>#g'
  case "${1-}" in
    log)
      [[ -r $log ]] || { print -u2 "aria: no log yet ($log)"; return 1 }
      # A batch still running has not been redacted yet (redaction happens
      # after exit); for a finished batch this sed is a no-op.
      tail -n 40 -- "$log" | sed -E "${redact}"
      return $? ;;
    stop)
      _aria_running "$state" || { print -u2 "aria: not running"; return 1 }
      kill -TERM -- "$(<"$state/pid")"
      print "aria: stopping gracefully — interrupted files resume on the next aria"
      return 0 ;;
    -h|--help)
      print "usage: aria [start] | aria stop | aria log — stuck links: rm $session"
      return 0 ;;
    ""|start) ;;
    *) print -u2 "aria: unknown argument '$1' — use: aria | aria stop | aria log"; return 2 ;;
  esac
  if _aria_running "$state"; then
    print -u2 "aria: a batch is already running (pid $(<$state/pid)) — nothing started"
    print -u2 "aria: links.txt is picked up by the next start · progress: aria log"
    return 1
  fi
  mkdir -p -m 700 -- "$state"; chmod 700 -- "$state"; mkdir -p -- "$lane"
  local taken=""
  if [[ -f $links_file ]]; then
    taken="$state/links-$(date +%Y%m%d-%H%M%S).txt"
    mv -- "$links_file" "$taken" || { print -u2 "aria: cannot move $links_file"; return 1 }
    chmod 600 -- "$taken"
    grep -qE '^[[:space:]]*http://' "$taken" && \
      print -u2 "aria: warning — plain http:// link(s) in this batch (query tokens travel unencrypted)"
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
  #
  # Flag rationale (2026-12-13 review):
  #   --min-split-size=64M  the 20M default means many segments → many write
  #                         streams on one HDD; fewer, chunkier segments
  #   --disk-cache=64M      aria2 coalesces and reorders flushes by file
  #                         offset — smoother HDD writes than the 16M default
  #   --all-proxy=""        pin to the default route: a stray http_proxy/
  #                         all_proxy env var would silently re-route the
  #                         batch — and receive its tokens
  #   --enable-mmap DROPPED — an mmap'd file on a USB hiccup raises SIGBUS
  #                         and kills aria2 before the session is saved
  #   --save-session-interval=60 — session also saved mid-run, not only on
  #                         clean exit (the session file is what `aria`
  #                         replays; the links-*.txt copies are its twin)
  (
    # The log carries failed links' query tokens — never create it world-
    # readable; a pre-existing log keeps its old mode, so chmod it too.
    umask 077
    [[ -e $log ]] && chmod 600 -- "$log"
    command aria2c \
      -i "$input" \
      -d "$lane" \
      -j 2 \
      -x 8 \
      -s 8 \
      --min-split-size=64M \
      --disk-cache=64M \
      --all-proxy="" \
      --user-agent='Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Safari/537.36' \
      --header='Accept-Language: en-US,en;q=0.9' \
      --file-allocation=falloc \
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
      --save-session-interval=60 \
      --save-session="$session" \
      > "$log" 2>&1 < /dev/null &
    local apid=$!
    print -r -- "$apid" > "$state/pid"
    wait "$apid"
    local rc=$?
    rm -f -- "$state/pid"
    print -r -- "--- aria2c exited rc=$rc at $(date '+%Y-%m-%d %H:%M:%S') ---" >> "$log"
    # Strip the failed links' query tokens from the log (ERROR/Exception
    # lines + results table rows). Idempotent, so `aria log`'s re-redaction
    # never doubles the marker.
    sed -i -E "${redact}" -- "$log"
    local ok err left msg
    ok=$(grep -c -E '\|OK +\|' "$log")
    err=$(grep -c -E '\|ERR +\|' "$log")
    left=$(print -rl -- "$lane"/**/*.aria2(N) | grep -c .)
    rm -f -- "$input"
    # rc 13 = file already existed: a re-fed link for something the lane
    # already has. BUT aria2's exit status is the LAST error encountered —
    # rc 13 can sit on top of earlier real failures. Prune like a clean
    # finish only when 13 is the ONLY error code in the log; otherwise the
    # links and session survive for the next aria.
    if (( rc == 0 )); then
      rm -f -- "$state"/links-*.txt(N) "$session"
      msg="finished — $ok ok"
    elif (( rc == 13 )); then
      if (( $(grep -oE 'errorCode=[0-9]+' "$log" | grep -vcE '=13$') == 0 )); then
        rm -f -- "$state"/links-*.txt(N) "$session"
        msg="finished — $ok ok, $err link(s) already complete"
      else
        msg="ended with errors — $ok ok, $err failed, $left unfinished (links kept, retried by the next aria)"
      fi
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
  if ! _aria_running "$state"; then
    print -u2 "aria: aria2c exited immediately — last log lines:"
    tail -n 5 -- "$log" | sed -E "${redact}" >&2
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
