#!/usr/bin/env bash
# Run in a disposable recording directory containing docs/tapes.
set -euo pipefail
# Name the command that stopped the prep: the workflow keeps only this script's output.
# No -E: inherited into subshells, the trap would report one failure twice.
trap 'status=$?; printf "prepare.sh: line %s exited %s: %s\n" "$LINENO" "$status" "$BASH_COMMAND" >&2' ERR
slug=${1:?Usage: bash docs/tapes/prepare.sh SLUG}
slugs=(getting-started wip-up wip-build wip-shell wip-logs wip-sync wip-sandbox wip-security-scan wip-init wip-ps wip-config wip-volume wip-doctor wip-version wip-help wip-manual wip-stop wip-restart wip-down wip-exec wip-run wip-dispatch wip-sandbox-relay wip-help-ai wip-init-ai)
# The local AI takes pull llm_model and ask llm_demo_model, the same weights with
# temperature 0 (no sampling, so the answer depends on the prompt; the manual in it is
# downloaded live), an 8192-token context (help --ai sends about 3500 tokens with the manual)
# and llm_threads threads, the llm sandbox's cpus.
# Their tapes export llm_demo_model as WIP_AI_MODEL.
llm_model=qwen2.5:3b
llm_demo_model=qwen2.5:3b-demo
llm_threads=3
if [[ $slug == --list ]]; then
  printf '%s\n' "${slugs[@]}"
  exit 0
fi
if [[ " ${slugs[*]} " != *" $slug "* || $slug == *[[:space:]]* ]]; then
  echo 'Unknown tape' >&2
  exit 1
fi
if [[ ! -f .wip-tapes-recording ]]; then
  echo 'Create .wip-tapes-recording in a disposable recording directory first.' >&2
  exit 1
fi
# A wip-sandbox-relay take that did not reach its hidden teardown leaves the stub and the
# relay running, and the relay's lock would refuse the next take's relay.
# Other takes do not use the relay, so a failed stop only stops the relay take.
if [[ -f .relay-take.pids ]] &&
  ! powershell -NoProfile -ExecutionPolicy Bypass -File docs/tapes/relay-take.ps1 -Stop; then
  if [[ $slug == wip-sandbox-relay ]]; then
    echo 'Could not stop the previous relay take; see the error above.' >&2
    exit 1
  fi
  echo 'Could not stop the previous relay take; continuing, because this take does not use it.' >&2
fi
# The take runs the real shim from this repository; copy it beside docs/ (README.md).
# Checked before the warmup, which takes minutes on a cold host.
if [[ $slug == wip-sandbox-relay && ! -f scripts/herdr-report ]]; then
  echo 'Copy scripts/herdr-report into the recording directory first.' >&2
  exit 1
fi
# A local AI take whose cleanup did not finish leaves its sandboxes, volume and networks.
# Only the local AI takes need them gone, as for the relay above.
# Its log is printed here, since the workflow keeps llm-cleanup.log only for AI takes and
# the next AI take's preparation replaces it.
if [[ -f .llm-take ]]; then
  cleanup_from=1
  if [[ -f llm-cleanup.log ]]; then
    cleanup_from=$(( $(wc -l < llm-cleanup.log) + 1 ))
  fi
  cleanup_status=0
  bash docs/tapes/llm-take.sh cleanup || cleanup_status=$?
  echo 'Cleanup of the previous local AI take (llm-cleanup.log):'
  tail -n "+$cleanup_from" llm-cleanup.log 2> /dev/null || true
  if (( cleanup_status != 0 )); then
    if [[ $slug == wip-*-ai ]]; then
      echo 'Could not clean up the previous local AI take.' >&2
      exit 1
    fi
    echo 'Could not clean up the previous local AI take; continuing, because this take does not use it.' >&2
  fi
fi
# The local AI takes run a Linux build of wip inside their sandbox (README.md).
if [[ $slug == wip-*-ai && ! -f linux-x64/wip ]]; then
  echo 'Copy a linux-x64 build of wip to linux-x64/wip in the recording directory first.' >&2
  exit 1
fi
if [[ -f wip.yml ]]; then
  # Missing containers or sandboxes must not prevent the next take.
  wip down || true
  for sandbox in demo scanner target reporter; do
    if grep -q "^  - name: ${sandbox}$" wip.yml; then
      wip sandbox destroy "$sandbox" || true
    fi
  done
fi
# The local AI takes use their own fixture and image, and none of the stack warmed below.
if [[ $slug == wip-*-ai ]]; then
  # Git Bash would rewrite the container paths below for the native wip.exe.
  export MSYS_NO_PATHCONV=1
  # From here, llm-take.sh cleanup removes what this take creates, even if prep fails.
  touch .llm-take
  rm -f llm-cleanup.log
  cp docs/tapes/llm.yml llm.yml
  cp llm.yml wip.yml
  rm -rf llm-context
  mkdir -p llm-context
  cp docs/tapes/llm.Dockerfile llm-context/Dockerfile
  cp linux-x64/wip llm-context/wip

  # The workflow stops this script after PREPARE_TIMEOUT_SECONDS from outside, which skips
  # the ERR trap. Each step gets at most what is left of that limit minus a minute, so a slow
  # step stops here and the log names it. Without the variable (a local run), only the
  # steps' own limits apply. Exit status 124 means the preparation limit ran out, as when
  # the workflow stops this script; a step stopped by its own, shorter limit returns 1.
  if [[ -n ${PREPARE_TIMEOUT_SECONDS:-} ]]; then
    llm_deadline=$(( PREPARE_TIMEOUT_SECONDS - 60 ))
  else
    llm_deadline=$(( SECONDS + 86400 ))
  fi
  step() {
    local limit=$1 left=$(( llm_deadline - SECONDS )) status=0 capped=0
    shift
    if (( left <= 0 )); then
      echo "prepare.sh: no time left for: $*" >&2
      return 124
    fi
    (( limit <= left )) || { limit=$left; capped=1; }
    timeout "$limit" "$@" || status=$?
    if (( status == 124 )); then
      if (( capped )); then
        echo "prepare.sh: stopped at the preparation limit after ${limit} seconds: $*" >&2
        return 124
      fi
      echo "prepare.sh: stopped after its own ${limit}-second limit: $*" >&2
      return 1
    fi
    return "$status"
  }
  step 900 wip build

  # Waits until ollama serve, the image's command, answers inside the sandbox: at most $2
  # seconds, and like step, never past llm_deadline.
  wait_for_ollama() {
    local deadline=$(( SECONDS + $2 )) left capped=0
    (( deadline <= llm_deadline )) || { deadline=$llm_deadline; capped=1; }
    while true; do
      left=$(( deadline - SECONDS ))
      if (( left <= 0 )); then
        if (( capped )); then
          echo "prepare.sh: ollama serve in $1 did not answer before the preparation limit" >&2
          return 124
        fi
        echo "prepare.sh: ollama serve in $1 did not answer within $2 seconds" >&2
        return 1
      fi
      (( left <= 30 )) || left=30
      if timeout "$left" wip sandbox exec --timeout 20 "$1" -- ollama list > /dev/null 2>&1; then
        return 0
      fi
      sleep 2
    done
  }

  # Fetch the model through the egress gateway into the persistent volume, then remove
  # the only sandbox that can reach the internet.
  step 600 wip sandbox create llm-pull
  wait_for_ollama llm-pull 120
  # llm declares cpus: '3', which the backend refuses on a machine with fewer.
  cpu_count=$(step 60 wip sandbox exec --timeout 30 llm-pull -- nproc | tr -d '\r')
  echo "check: the sandboxes see ${cpu_count} CPUs"
  if (( cpu_count < llm_threads )); then
    echo "check failed: llm needs ${llm_threads} CPUs" >&2
    exit 1
  fi
  step 960 wip sandbox exec --timeout 900 llm-pull -- ollama pull "$llm_model"
  echo "check: llm-pull fetched $llm_model through the egress gateway"
  # Without a cap matching the CPU quota, Ollama starts a thread per visible CPU and
  # generation stalls. The format's \n are printf escapes, so no newline crosses wslc.
  step 360 wip sandbox exec --timeout 300 llm-pull -- sh -c \
    'printf "FROM %s\nPARAMETER num_thread %s\nPARAMETER num_ctx 8192\nPARAMETER temperature 0\n" "$1" "$2" > /tmp/Modelfile && ollama create "$3" -f /tmp/Modelfile' \
    sh "$llm_model" "$llm_threads" "$llm_demo_model"
  echo "check: created $llm_demo_model from $llm_model"
  # wip help --ai answers from the wiki manual. llm cannot fetch it, so download it here
  # into XDG_DATA_HOME on the volume; the directory must exist or wip writes a relative path.
  step 360 wip sandbox exec --timeout 300 llm-pull -- sh -c 'mkdir -p "$XDG_DATA_HOME" && wip manual'
  step 300 wip sandbox destroy llm-pull
  echo 'check: llm-pull destroyed before llm starts'

  # Run Ollama on the internal network only, with the declared limits.
  step 600 wip sandbox create llm
  wait_for_ollama llm 120
  # Captured first: piped into grep, a step stopped by the preparation limit would end
  # with grep's 1 instead of its 124.
  models=$(step 60 wip sandbox exec --timeout 30 llm -- ollama list)
  grep -F "$llm_demo_model" <<< "$models"
  step 60 wip sandbox exec --timeout 30 llm -- sh -c 'test -s "$XDG_DATA_HOME/wip/manual/wip-sandbox.md"'
  # The help answer depends on the manual, which changes with the wiki: log which one this was.
  manual_hash=$(step 60 wip sandbox exec --timeout 30 llm -- sh -c 'cd "$XDG_DATA_HOME/wip/manual" && cat $(ls | sort) | sha256sum' | cut -c1-16)
  echo "check: manual pages sha256 ${manual_hash}"
  echo 'check: llm reads the manual llm-pull downloaded'
  # The API answers on loopback, so a failing curl below is the network, not the exec path.
  step 60 wip sandbox exec --timeout 30 llm -- curl -sSf -o /dev/null http://127.0.0.1:11434/api/version
  echo 'check: Ollama answers on loopback inside llm'
  for url in https://registry.ollama.ai/v2/ http://1.1.1.1/; do
    status=0
    step 60 wip sandbox exec --timeout 30 llm -- curl -sS --max-time 10 -o /dev/null "$url" || status=$?
    # curl: 6 could not resolve, 7 could not connect, 28 timed out.
    case $status in
      6|7|28) echo "check: egress from llm to $url failed (curl exit $status), as required" ;;
      # step's own message names it: the preparation limit ran out, not the network check.
      124) exit 124 ;;
      0)
        echo "check failed: llm reached $url" >&2
        exit 1
        ;;
      *)
        echo "check failed: the egress check for $url ended with $status, not a network error" >&2
        exit 1
        ;;
    esac
  done
  container=$(step 60 wip sandbox status llm | cut -f3 | tr -d '\r')
  inspect=$(step 60 wslc inspect --type container --format json "$container" | tr -d '\r')
  nano_cpus=$(grep -o '"NanoCpus": *[0-9]*' <<< "$inspect" | grep -o '[0-9]*$' | head -n 1 || true)
  memory=$(grep -o '"Memory": *[0-9]*' <<< "$inspect" | grep -o '[0-9]*$' | head -n 1 || true)
  echo "check: inspect of llm shows NanoCpus=${nano_cpus:-none} Memory=${memory:-none}"
  if [[ $nano_cpus != 3000000000 || $memory != 4294967296 ]]; then
    echo 'check failed: llm must show cpus 3 (3000000000) and memory 4g (4294967296)' >&2
    exit 1
  fi
  # Load the model now, so the visible request does not include loading it. --verbose
  # logs the load and prompt times, which tell how fast this machine runs the model.
  # ollama run reads a stdin that is not a terminal into the prompt, so give it none.
  # The status is kept, not negated: 124 is the preparation limit, which the workflow
  # reports as a timeout, and 1 a step stopped by its own limit or a failed load.
  load_status=0
  load_log=$(step 360 wip sandbox exec --timeout 300 llm -- \
    ollama run --verbose "$llm_demo_model" 'Reply with OK.' < /dev/null 2>&1) || load_status=$?
  if (( load_status != 0 )); then
    printf '%s\n' "$load_log" >&2
    exit "$load_status"
  fi
  grep -E 'duration|rate' <<< "$load_log" | tr -d '\r' || true
  echo "check: llm loaded $llm_demo_model"
  exit 0
fi
mkdir -p context/payload source
cp docs/tapes/Dockerfile context/Dockerfile
# A nonempty ignore file enables staging progress on local filesystems too.
printf 'ignored\n' > context/.dockerignore
for ((index=0; index<128; index++)); do
  printf 'recording fixture %s\n' "$index" > "context/payload/$index.txt"
done
printf 'original\n' > source/message.txt
# Reuse one warmup network instead of allocating another pool on every take.
network=wip-tapes-warm
sed "s/^network: wip-tapes$/network: $network/" docs/tapes/wip.yml > recording.yml
cp recording.yml wip.yml
# Warm the public base image and package layer before recording.
wip build
# Warm sidecar images before any visible startup, then leave no containers running.
wip up -d
wip down
# Use a fresh network so visible startup still includes network creation.
network="wip-tapes-$(date +%s)-$$-take"
sed "s/^network: wip-tapes$/network: $network/" docs/tapes/wip.yml > recording.yml
cp recording.yml wip.yml
# Invalidate COPY and the one-second build step for the visible build.
printf '%s\n' "$network" > context/payload/take.txt
case "$slug" in
  getting-started) mv wip.yml starter.yml ;;
  wip-shell|wip-logs|wip-sync|wip-ps|wip-stop|wip-restart|wip-down|wip-exec|wip-dispatch) wip up -d ;;
  # wip-run starts with no container running but keeps the source volume warmup mirrored into.
  wip-init|wip-config|wip-volume|wip-doctor|wip-version|wip-help|wip-manual)
    # These takes need no stack. Remove the source volume created during warmup.
    wslc volume remove wip-tapes-src || true
    ;;
esac
case "$slug" in
  wip-init)
    # This mktemp name pattern is reserved in the disposable recording directory.
    (
      shopt -s nullglob dotglob
      previous=
      if [[ -f .init-directory ]]; then
        previous=$(<.init-directory)
      fi
      for directory in ./wip-init.*; do
        [[ $directory =~ ^\./wip-init\.[[:alnum:]]{6}$ && -d $directory && ! -L $directory ]] || continue
        entries=("$directory"/*)
        if [[ ${#entries[@]} -eq 1 && ${entries[0]} == "$directory/wip.yml" && -f ${entries[0]} && ! -L ${entries[0]} ]]; then
          # Earlier takes may predate the current pointer. Recognize their starter.
          if [[ $directory == "$previous" ]] || grep -Fq '# TODO: rename freely, as long as it matches a key under dependencies: below' "${entries[0]}"; then
            rm -- "${entries[0]}"
          fi
        elif [[ $directory != "$previous" ]]; then
          continue
        fi
        rmdir -- "$directory" 2>/dev/null || true
      done
    )
    mktemp -d ./wip-init.XXXXXX > .init-directory
    ;;
  wip-volume) wip volume destroy scratch ;;
  wip-security-scan)
    # Clear the previous run first. A prep that fails after target is recreated would
    # otherwise leave the old IPAM address behind, and the take would record a scan of an
    # unreachable seed -- which ZAP reports as exit 0 with no findings, indistinguishable
    # from a clean target.
    rm -f .target-url
    zap_image='ghcr.io/zaproxy/zaproxy@sha256:5ccfff9a411743ab2615136a2edd7416bec9ce41572fa94e935df38c14adb2b6'
    cat >> wip.yml <<EOF
  - name: target
    image: ${zap_image}
    network: scan
    command: [python3, -m, http.server, '8080', --directory, /tmp]
  - name: scanner
    image: ${zap_image}
    network: scan
    command: [sleep, infinity]
networks:
  - name: scan
    internal: true
EOF
    cp wip.yml recording.yml
    # Creating target warms the pinned ZAP image and internal network before recording.
    wip sandbox create target
    wip sandbox exec target -- python3 -c "from pathlib import Path; Path('/tmp/index.html').write_text('<!doctype html><title>demo</title><p>ok</p>\n', encoding='utf-8')"
    target_ip=$(wip sandbox exec target -- python3 -c "import fcntl, socket, struct; s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); print(socket.inet_ntoa(fcntl.ioctl(s.fileno(), 0x8915, struct.pack('256s', b'eth0'))[20:24]))" | tr -d '\r\n')
    # sandbox create only reports the container as running, so on a cold host the server
    # is not listening yet. Retry instead of aborting the prep under set -e.
    for attempt in 1 2 3 4 5 6 7 8 9 10; do
      if wip sandbox exec target -- python3 -c "import urllib.request; urllib.request.urlopen('http://${target_ip}:8080/', timeout=5).read()"; then
        break
      fi
      if [[ $attempt -eq 10 ]]; then
        echo "target did not serve http://${target_ip}:8080/ after 10 attempts" >&2
        exit 1
      fi
      sleep 2
    done
    printf 'http://%s:8080/\n' "$target_ip" > .target-url
    ;;
  wip-sandbox-relay)
    rm -f reports.log relay.log relay.stdout.log .report-stub.ready .relay-take.failed .relay-take.shown
    cat >> wip.yml <<'EOF'
  - name: reporter
    image: wip-tapes-app:latest
    report_relay: true
EOF
    cp wip.yml recording.yml
    wip sandbox create reporter
    # Each file goes in as a base64 argument, with Windows line endings removed.
    # MSYS_NO_PATHCONV stops Git Bash from rewriting the /tmp paths for the native wip.exe.
    for pair in scripts/herdr-report:/tmp/herdr-report docs/tapes/demo-agent.sh:/tmp/demo-agent; do
      b64=$(tr -d '\r' < "${pair%%:*}" | base64 -w0)
      MSYS_NO_PATHCONV=1 wip sandbox exec reporter -- \
        sh -c 'printf %s "$1" | base64 -d > "$2" && chmod 755 "$2"' sh "$b64" "${pair#*:}"
    done
    MSYS_NO_PATHCONV=1 wip sandbox exec reporter -- test -x /tmp/herdr-report
    MSYS_NO_PATHCONV=1 wip sandbox exec reporter -- test -x /tmp/demo-agent
    ;;
esac
