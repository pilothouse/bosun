extension AgentTap {
    /// The poll script (see `AgentTap`). Arguments, per pane: `[pid=<pid>[@<started>]] <pane id> <known
    /// session id or -> <offset or -1>`; `pid=` names the Claude Code process the last poll found there and
    /// when it started (#156). Output, per pane in argument order: `BOSUN-TAP 1 <pane id>`, `session <session
    /// file as one line>` (or `session -`), then `claude <pid> <pane|tmux|known> <started|-> <config dir>`,
    /// optionally `chunk <start> <end>` + exactly `end - start` transcript bytes + a newline, then
    /// `BOSUN-TAP END`.
    ///
    /// A known process that still runs, started when it did and is still registered is the answer, with no
    /// process list and no tmux; on Linux that check launches nothing, on macOS one `ps -p`. A hint without
    /// a start can't tell the process from a later one given its pid, so it is never checked.
    /// Otherwise the pane is searched; on macOS one `ps -E` per run lists the tagged processes of every
    /// pane in it. macOS `/bin/sh` is bash 3.2, which misparses `case … )` inside `$( … )`.
    public static let script = """
    cap=\(chunkCap)
    # A poll runs no rc files, so tmux from Homebrew or /usr/local may be off PATH.
    PATH="$PATH:/usr/local/bin:/opt/homebrew/bin"
    # Read once per run, on the first search that needs them (#156): a run's cost doesn't grow with its panes.
    tagged=""; listed=""; clients=""; clients_listed=""; ptable=""
    # Every tagged process on macOS as `<pid> <pane id>` words, from one `ps -E` for all panes of the run.
    # Only tags in the UUID alphabet: the list is word-split unquoted below.
    list_tagged() {
      ps -E -ww -A -o pid=,command= 2>/dev/null | awk -v v="\(paneTagVariable)=" '{
        for (i = 2; i <= NF; i++) if (index($i, v) == 1) { t = substr($i, length(v) + 1); if (t ~ /^[0-9A-Fa-f-]+$/) print $1, t }
      }'
    }
    # Every process carrying the pane's tag: the pane's shell, Claude, Claude's children. Sets `pids`.
    tagged_pids() {
      if [ -r /proc/self/environ ]; then
        pids=$(grep -l -F "\(paneTagVariable)=$pane" /proc/[0-9]*/environ 2>/dev/null | sed 's|^/proc/||; s|/environ$||')
        return 0
      fi
      pids=""; p=""
      for w in $tagged; do
        if [ -z "$p" ]; then p="$w"; else
          [ "$w" = "$pane" ] && pids="$pids $p"
          p=""
        fi
      done
    }
    # CLAUDE_CONFIG_DIR as set in a process's own environment, if it is.
    config_dir_of() {
      if [ -r "/proc/$1/environ" ]; then
        tr '\\000' '\\n' < "/proc/$1/environ" | sed -n 's/^CLAUDE_CONFIG_DIR=//p' | head -n 1
      else
        ps -E -ww -p "$1" -o command= 2>/dev/null | tr ' ' '\\n' | sed -n 's/^CLAUDE_CONFIG_DIR=//p' | head -n 1
      fi
    }
    # Of the given pids, the session file of the newest one Claude Code registered (<config>/sessions/<pid>.json).
    session_of() {
      found=""
      for pid in $1; do
        for d in "${CLAUDE_CONFIG_DIR:-$HOME/.claude}" "$HOME/.claude"; do
          f="$d/sessions/$pid.json"
          if [ -f "$f" ]; then
            if [ -z "$found" ] || [ "$f" -nt "$found" ]; then found="$f"; fi
            break
          fi
        done
      done
      if [ -z "$found" ]; then
        for pid in $1; do
          d=$(config_dir_of "$pid")
          f="$d/sessions/$pid.json"
          if [ -n "$d" ] && [ -f "$f" ]; then
            if [ -z "$found" ] || [ "$f" -nt "$found" ]; then found="$f"; fi
          fi
        done
      fi
      echo "$found"
    }
    # When process $1 started, as `started`: field 22 of /proc/<pid>/stat (launches nothing), else
    # `ps -o lstart` with `_` for spaces; `-` when neither tells.
    start_of() {
      started=-
      if [ -r "/proc/$1/stat" ]; then
        read -r stat < "/proc/$1/stat" || return 0
        set -- ${stat##*') '}
        [ $# -ge 20 ] && started=${20}
      else
        set -- $(ps -o lstart= -p "$1" 2>/dev/null)
        [ $# -ge 5 ] && started="${1}_${2}_${3}_${4}_${5}"
      fi
      case "$started" in *[!A-Za-z0-9:._-]*|'') started=- ;; esac
    }
    # The session file of the process the last poll found ($1, started at $2), if it still runs, is still
    # the process that started then — not a later one given its pid — and is still registered. Without a
    # start to compare, it can't be told from a later one: a miss. Sets `best`; lists no process.
    known_session() {
      case "$2" in ''|-) return 0 ;; esac
      kill -0 "$1" 2>/dev/null || return 0
      start_of "$1"; [ "$started" = "$2" ] || return 0
      for d in "${CLAUDE_CONFIG_DIR:-$HOME/.claude}" "$HOME/.claude"; do
        if [ -f "$d/sessions/$1.json" ]; then best="$d/sessions/$1.json"; return 0; fi
      done
      d=$(config_dir_of "$1")
      if [ -n "$d" ] && [ -f "$d/sessions/$1.json" ]; then best="$d/sessions/$1.json"; fi
    }
    # The given pids and every process below them, from the process table (`ptable`).
    tree_of() {
      roots=$(echo $1)
      [ -n "$roots" ] || return 0
      echo "$ptable" | awk -v roots="$roots" '
        BEGIN { n = split(roots, r, " "); for (i = 1; i <= n; i++) keep[r[i]] = 1 }
        { parent[$1] = $2 }
        END {
          grew = 1
          while (grew) {
            grew = 0
            for (p in parent) if (!(p in keep) && (parent[p] in keep)) { keep[p] = 1; grew = 1 }
          }
          for (p in keep) print p
        }'
    }
    # Every client of this user's tmux servers as `<client pid> <session id> <active pane pid> <socket>`.
    list_clients() {
      command -v tmux >/dev/null 2>&1 || return 0
      for sock in "${TMUX_TMPDIR:-/tmp}/tmux-$(id -u)"/*; do
        [ -e "$sock" ] || continue
        tmux -S "$sock" list-clients -F '#{client_pid} #{session_id} #{pane_pid}' 2>/dev/null |
          while read -r cpid sess active; do echo "$cpid $sess $active $sock"; done
      done
    }
    # tmux (#144): a tab that attaches to tmux tags only the tmux client; Claude runs under the server, which
    # is usually older than the tab. For each client (`clients`) that is one of the given pids: a `client`
    # line, `active <pid>` for the pane the client shows, `pane <pid>` for every pane of its session.
    tmux_view() {
      [ -n "$clients" ] || return 0
      echo "$clients" | while read -r cpid sess active sock; do
        mine=""
        for p in $1; do [ "$p" = "$cpid" ] && mine=1; done
        [ -n "$mine" ] || continue
        echo "client"
        [ -n "$active" ] && echo "active $active"
        tmux -S "$sock" list-panes -s -t "$sess" -F '#{pane_pid}' 2>/dev/null | sed 's/^/pane /'
      done
    }
    while [ $# -ge 3 ]; do
      known=""; known_started=""
      case "$1" in pid=*) known="${1#pid=}"; shift ;; esac
      case "$known" in *@*) known_started="${known#*@}"; known="${known%%@*}" ;; esac
      [ $# -ge 3 ] || break
      pane="$1"; want="$2"; offset="$3"; shift 3
      echo "BOSUN-TAP 1 $pane"
      best=""; how=known
      [ -n "$known" ] && known_session "$known" "$known_started"
      if [ -z "$best" ]; then
        how=pane
        if [ -z "$listed" ] && [ ! -r /proc/self/environ ]; then tagged=$(list_tagged); listed=1; fi
        tagged_pids
        if [ -z "$clients_listed" ]; then clients=$(list_clients); clients_listed=1; fi
        view=$(tmux_view "$pids")
        if [ -n "$view" ]; then
          [ -n "$ptable" ] || ptable=$(ps -A -o pid= -o ppid= 2>/dev/null)
          # The active pane's Claude, else any in the session; never the plain tag search: a server this tab's
          # client started copied the tag into its global environment, so other tabs' sessions carry it too.
          how=tmux
          best=$(session_of "$(tree_of "$(echo "$view" | sed -n 's/^active //p')")")
          [ -z "$best" ] && best=$(session_of "$(tree_of "$(echo "$view" | sed -n 's/^pane //p')")")
        else
          best=$(session_of "$pids")
        fi
      fi
      if [ -z "$best" ]; then echo "session -"; echo "BOSUN-TAP END"; continue; fi
      dir="${best%/sessions/*}"
      line=$(tr -d '\\n' < "$best" | head -c \(sessionFileCap))
      printf 'session %s\\n' "$line"
      claude="${best##*/}"; claude="${claude%.json}"
      if [ "$how" = known ]; then started="$known_started"; else start_of "$claude"; fi
      printf 'claude %s %s %s %s\\n' "$claude" "$how" "$started" "$dir"
      # The session id, read in the shell: the value after the last "sessionId" key, UUID alphabet only.
      sid=${line##*'"sessionId"'}
      [ "$sid" = "$line" ] && sid=""
      sid=${sid#*'"'}; sid=${sid%%'"'*}
      case "$sid" in *[!A-Za-z0-9-]*) sid="" ;; esac
      # The newest transcript of that session.
      t=""
      if [ -n "$sid" ]; then
        for f in "$dir"/projects/*/"$sid.jsonl"; do
          if [ -f "$f" ] && { [ -z "$t" ] || [ "$f" -nt "$t" ]; }; then t="$f"; fi
        done
      fi
      if [ -n "$t" ]; then
        for size in $(wc -c < "$t"); do :; done
        start="$offset"
        if [ "$sid" != "$want" ] || [ "$start" -lt 0 ] || [ "$start" -gt "$size" ]; then start=$((size - cap)); fi
        [ $((size - start)) -gt "$cap" ] && start=$((size - cap))
        [ "$start" -lt 0 ] && start=0
        echo "chunk $start $size"
        [ "$size" -gt "$start" ] && tail -c +$((start + 1)) "$t" | head -c $((size - start))
        echo
      fi
      echo "BOSUN-TAP END"
    done

    """
}
