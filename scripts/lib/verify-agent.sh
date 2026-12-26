# shellcheck shell=bash
# Agent area: locked NuGet restore, format check, build with warnings as
# errors, tests, the unsigned MSI, and the unsigned EXE. Sourced by scripts/verify.sh.
#
# Agent build contract:
# - Every command runs with agent/ as the working directory, so agent/global.json
#   selects the SDK.
# - WSL (/proc/version mentions Microsoft): the Windows dotnet.exe through
#   interop, never a Linux dotnet. Git Bash on Windows (uname -s is MINGW* or
#   MSYS*, the CI Windows runner): dotnet. Anything else, or a missing or
#   unsuitable SDK, is an environment error (exit 2).
# - MSI: <dotnet> build installer/Mashkif.Installer.wixproj -c Release
#   writes agent/artifacts/msi/Mashkif-<version>-x64.msi, before the tests,
#   because Mashkif.Installer.Tests reads its tables.
# - EXE: <dotnet> build bundle/Mashkif.Bundle.wixproj -c Release, after the
#   MSI it embeds, writes agent/artifacts/exe/Mashkif-<version>-x64.exe.
#   "wix burn extract -oba" (the wix tool pinned in .config/dotnet-tools.json)
#   writes its manifest into a scratch folder that Mashkif.Installer.Tests
#   reads through MASHKIF_TEST_BUNDLE_BA.
# - WiX 7 needs its OSMF EULA accepted: AcceptEula=wix7 (Directory.Build.props)
#   for the builds, -acceptEula wix7 on each wix command.
# - Install tests (tests/Mashkif.Install.Tests, outside the solution) run only
#   on a GitHub-hosted runner.
# - Both test steps write a TRX report into <scratch>/test-results/<step>/
#   when the test run ends by itself. A run that completes no test for the
#   hang timeout is dumped (Microsoft.Testing.Extensions.HangDump, Triage type)
#   and killed; it then writes no TRX, but HangDump prints the tests that were
#   still running to the step log and writes them into a .log file next to
#   the dump. In CI the scratch folder stays when a check fails, so the
#   workflow can upload the reports, dumps, and installer logs.
# - Without MASHKIF_AGENT_PHASE every phase runs, in the order of _AGENT_PHASES.
#   The CI job sets it to run one phase in each workflow step, because GitHub
#   keeps the step times when the runner is lost and its log is not. The first
#   phase passes the scratch folder and the time limit on through GITHUB_ENV.
# - "dotnet test" prints nothing before a test run ends, so the install tests
#   write each command to install-commands.log, which the step log follows.

_AGENT_DIR="$MASHKIF_ROOT/agent"
_AGENT_SDK_HINT="install the .NET 10 SDK"
# Not in Mashkif.Agent.slnx: it changes the machine (see _agent_may_install).
_AGENT_INSTALL_TESTS="tests/Mashkif.Install.Tests/Mashkif.Install.Tests.csproj"
_AGENT_PHASES=(prepare msi exe unit_tests upgrade_installers install_tests)
_AGENT_PASSED_PHASES="passed-phases.txt"
_AGENT_CSIDL_COMMON_APPDATA=35
# The unit tests take seconds. The install test limit is longer than one process
# run (RunTimeout, 10 minutes), so a slow installer fails with its own message first.
_AGENT_UNIT_TEST_HANG_TIMEOUT=5m
_AGENT_INSTALL_TEST_HANG_TIMEOUT=15m

# _agent_select_dotnet: sets _AGENT_DOTNET and _AGENT_HOST (wsl or gitbash).
_agent_select_dotnet() {
  case "$(uname -s)" in
    MINGW* | MSYS*)
      _AGENT_HOST=gitbash
      _AGENT_DOTNET=dotnet
      ;;
    *)
      if grep -qi microsoft /proc/version 2>/dev/null; then
        _AGENT_HOST=wsl
        _AGENT_DOTNET=dotnet.exe
      else
        fail "the agent area runs only in WSL or in Git Bash on Windows; $_AGENT_SDK_HINT on Windows"
        return "$MASHKIF_EXIT_ENV"
      fi
      ;;
  esac
  require_cmd "$_AGENT_DOTNET" "$_AGENT_SDK_HINT"
}

# _agent_windows_path <path>: prints the Windows form of a local path.
_agent_windows_path() {
  case "$_AGENT_HOST" in
    wsl) wslpath -w "$1" ;;
    gitbash) cygpath -w "$1" ;;
  esac
}

# _agent_dotnet <args...>: runs the SDK from agent/.
_agent_dotnet() {
  (cd "$_AGENT_DIR" && "$_AGENT_DOTNET" "$@")
}

# _agent_global_json_version: prints sdk.version from agent/global.json.
_agent_global_json_version() {
  sed -n 's/^[[:space:]]*"version"[[:space:]]*:[[:space:]]*"\([0-9][0-9.]*\)".*/\1/p' "$_AGENT_DIR/global.json" | head -n 1
}

_agent_check_sdk() {
  local pinned actual
  pinned="$(_agent_global_json_version)"
  if [[ ! "$pinned" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    fail "cannot read sdk.version from agent/global.json"
    return "$MASHKIF_EXIT_ENV"
  fi
  if ! actual="$(_agent_dotnet --version 2>&1)"; then
    printf '%s\n' "$actual" >&2
    fail "the .NET SDK $pinned that agent/global.json pins is not installed on Windows"
    return "$MASHKIF_EXIT_ENV"
  fi
  actual="${actual//$'\r'/}"
  if [[ "$actual" != "$pinned" ]]; then
    fail "dotnet --version is $actual, but agent/global.json pins $pinned"
    return "$MASHKIF_EXIT_ENV"
  fi
  log "  SDK $actual ($_AGENT_HOST: $_AGENT_DOTNET)"
}

# _agent_version: prints <Version> from agent/Directory.Build.props.
_agent_version() {
  sed -n 's:.*<Version>\([^<]*\)</Version>.*:\1:p' "$_AGENT_DIR/Directory.Build.props" | head -n 1
}

# _agent_step <name> <dotnet args...>: runs one check and reports it.
_agent_step() {
  local name="$1"
  shift
  log "  -> $name: $_AGENT_DOTNET $*"
  if ! _agent_dotnet "$@" >&2; then
    log "  FAIL  $name"
    return "$MASHKIF_EXIT_FAILED"
  fi
  log "  ok    $name"
}

verify_agent() {
  _agent_select_dotnet || return
  if [[ "$_AGENT_HOST" == wsl ]] && [[ "$(wslpath -w "$_AGENT_DIR")" == \\\\* ]]; then
    fail "dotnet.exe cannot build from a WSL file system path; use a checkout on a Windows drive (/mnt/<drive>/...)"
    return "$MASHKIF_EXIT_ENV"
  fi

  # Quiet, reproducible SDK runs that leave no build servers behind.
  export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1 DOTNET_SKIP_FIRST_TIME_EXPERIENCE=1 MSBUILDDISABLENODEREUSE=1
  _agent_check_sdk || return

  local -a phases=("${_AGENT_PHASES[@]}")
  local scratch
  if [[ -n "${MASHKIF_AGENT_PHASE:-}" ]]; then
    _agent_check_phase || return
    phases=("$MASHKIF_AGENT_PHASE")
  fi
  if [[ "${phases[0]}" == "${_AGENT_PHASES[0]}" ]]; then
    scratch="$(mashkif_mktemp agent-tests)" || return "$MASHKIF_EXIT_ENV"
  else
    scratch="$MASHKIF_AGENT_SCRATCH"
  fi

  MASHKIF_TEST_TMP="$(_agent_windows_path "$scratch")"
  MASHKIF_TEST_BUNDLE_BA="$MASHKIF_TEST_TMP\\bundle-ba"
  export MASHKIF_TEST_TMP MASHKIF_TEST_BUNDLE_BA
  if [[ "$_AGENT_HOST" == wsl ]]; then
    # Environment variables reach Windows processes only through WSLENV.
    export WSLENV="${WSLENV:+$WSLENV:}DOTNET_CLI_TELEMETRY_OPTOUT:DOTNET_NOLOGO:DOTNET_SKIP_FIRST_TIME_EXPERIENCE:MSBUILDDISABLENODEREUSE:MASHKIF_TEST_TMP:MASHKIF_TEST_BUNDLE_BA"
  fi

  local rc=0 phase
  for phase in "${phases[@]}"; do
    "_agent_phase_$phase" "$scratch" || rc=$?
    ((rc == 0)) || break
    printf '%s\n' "$phase" >>"$scratch/$_AGENT_PASSED_PHASES"
  done

  if ((rc != 0)) && [[ "${GITHUB_ACTIONS:-}" == true ]]; then
    log "  kept $scratch for the diagnostics upload"
  elif ((rc == 0)) && [[ "$phase" != "${_AGENT_PHASES[-1]}" ]]; then
    _agent_hand_over "$scratch"
  else
    rm -rf -- "$scratch"
  fi
  return "$rc"
}

_agent_check_phase() {
  local phase expected="" passed=""
  if [[ -z "${GITHUB_ENV:-}" || -z "${MASHKIF_AGENT_MINUTES_LEFT:-}" ]]; then
    fail "MASHKIF_AGENT_PHASE is only for the agent job in .github/workflows/ci.yml"
    return "$MASHKIF_EXIT_ENV"
  fi
  for phase in "${_AGENT_PHASES[@]}"; do
    [[ "$phase" == "$MASHKIF_AGENT_PHASE" ]] && break
    expected+="$phase "
  done
  if [[ "$phase" != "$MASHKIF_AGENT_PHASE" ]]; then
    fail "unknown agent phase: $MASHKIF_AGENT_PHASE (phases: ${_AGENT_PHASES[*]})"
    return "$MASHKIF_EXIT_ENV"
  fi
  if [[ -n "$expected" && -f "${MASHKIF_AGENT_SCRATCH:-}/$_AGENT_PASSED_PHASES" ]]; then
    passed="$(tr '\n' ' ' <"$MASHKIF_AGENT_SCRATCH/$_AGENT_PASSED_PHASES")"
  fi
  if [[ "$passed" != "$expected" ]]; then
    fail "agent phase $MASHKIF_AGENT_PHASE needs these phases first: $expected(passed: ${passed:-none})"
    return "$MASHKIF_EXIT_ENV"
  fi
}

_agent_hand_over() {
  local scratch="$1" deadline minutes
  deadline="${MASHKIF_AGENT_DEADLINE:-$((EPOCHSECONDS - SECONDS + MASHKIF_AGENT_MINUTES_LEFT * 60))}"
  minutes=$(((deadline - EPOCHSECONDS) / 60))
  ((minutes >= 1)) || minutes=1
  {
    printf 'MASHKIF_AGENT_SCRATCH=%s\n' "$scratch"
    printf 'MASHKIF_AGENT_DEADLINE=%s\n' "$deadline"
    printf 'MASHKIF_AGENT_MINUTES_LEFT=%s\n' "$minutes"
  } >>"$GITHUB_ENV"
}

# _agent_test_diagnostics <scratch> <step> <hang timeout>: prints the test
# options for a TRX report and a hang dump into <scratch>/test-results/<step>.
# A Triage dump holds the stacks without user data such as paths or
# passwords; the artifact of a public repository is readable by anyone
# signed in to GitHub.
_agent_test_diagnostics() {
  local results="$1/test-results/$2"
  mkdir -p -- "$results"
  printf '%s\n' --results-directory "$(_agent_windows_path "$results")" --report-xunit-trx \
    --hangdump --hangdump-timeout "$3" --hangdump-type Triage
}

# _agent_check_msi_compile_items: the MSI project must not compile any source
# of the bundle. WixToolset.Sdk compiles every **/*.wxs below a project
# folder, so a bundle source below agent/installer/ would join the MSI.
_agent_check_msi_compile_items() {
  local items paths
  log "  -> msi compile items: $_AGENT_DOTNET msbuild installer/Mashkif.Installer.wixproj -getItem:Compile"
  if ! items="$(_agent_dotnet msbuild installer/Mashkif.Installer.wixproj -getItem:Compile -p:Configuration=Release -nologo 2>&1)"; then
    printf '%s\n' "$items" >&2
    log "  FAIL  msi compile items"
    return "$MASHKIF_EXIT_FAILED"
  fi
  if ! grep -qF 'Package.wxs' <<<"$items"; then
    printf '%s\n' "$items" >&2
    fail "the MSI compile items do not list Package.wxs; the check cannot see the MSI sources"
    return "$MASHKIF_EXIT_FAILED"
  fi
  # msbuild prints JSON with Windows paths (backslashes escaped as \\);
  # compare them with single forward slashes and in lower case.
  local backslash=$'\\'
  paths="${items//"$backslash"//}"
  paths="${paths//\/\//\/}"
  if [[ "${paths,,}" == *agent/bundle/* ]]; then
    printf '%s\n' "$items" >&2
    fail "the MSI project compiles a file under agent/bundle/"
    return "$MASHKIF_EXIT_FAILED"
  fi
  log "  ok    msi compile items"
}

# _agent_build_bundle <step> <artifacts-root> <ba-folder> [msbuild args...]:
# builds the EXE from the MSI under <artifacts-root>/msi/, checks it, and
# extracts the bootstrapper application data (its Burn manifest) into
# <ba-folder>. <artifacts-root> is a local path without a trailing slash.
_agent_build_bundle() {
  local step="$1" root="$2" ba="$3" version exe arg
  shift 3
  version="$(_agent_version)"
  for arg in "$@"; do
    [[ "$arg" == -p:Version=* ]] && version="${arg#-p:Version=}"
  done
  exe="$root/exe/Mashkif-$version-x64.exe"
  rm -f -- "$exe"
  _agent_step "$step" build bundle/Mashkif.Bundle.wixproj -c Release --no-restore --no-incremental -warnaserror \
    --disable-build-servers "-p:ArtifactsRoot=$(_agent_windows_path "$root")\\" "$@" || return
  if [[ ! -s "$exe" ]]; then
    fail "the bundle build did not produce $exe"
    return "$MASHKIF_EXIT_FAILED"
  fi
  log "  EXE   ${exe#"$MASHKIF_ROOT"/} ($(wc -c <"$exe") bytes)"
  mkdir -p -- "$ba" "$ba.work"
  _agent_step "$step extract" wix burn extract "$(_agent_windows_path "$exe")" -oba "$(_agent_windows_path "$ba")" \
    -intermediateFolder "$(_agent_windows_path "$ba.work")" -acceptEula wix7 || return
  rm -rf -- "$ba.work"
  if [[ ! -s "$ba/manifest.xml" || ! -s "$ba/BootstrapperApplicationData.xml" ]]; then
    fail "wix burn extract did not write manifest.xml and BootstrapperApplicationData.xml into $ba"
    return "$MASHKIF_EXIT_FAILED"
  fi
}

_agent_msi_path() {
  printf '%s\n' "$_AGENT_DIR/artifacts/msi/Mashkif-$(_agent_version)-x64.msi"
}

_agent_phase_prepare() {
  if [[ -z "$(_agent_version)" ]]; then
    fail "cannot read <Version> from agent/Directory.Build.props"
    return "$MASHKIF_EXIT_FAILED"
  fi
  rm -f -- "$(_agent_msi_path)"

  _agent_step "restore (locked)" restore Mashkif.Agent.slnx --locked-mode || return
  _agent_step "restore installer (locked)" restore installer/Mashkif.Installer.wixproj --locked-mode || return
  _agent_step "restore bundle (locked)" restore bundle/Mashkif.Bundle.wixproj --locked-mode || return
  _agent_step "restore install tests (locked)" restore "$_AGENT_INSTALL_TESTS" --locked-mode || return
  _agent_step "tool restore" tool restore || return
  _agent_step "format" format Mashkif.Agent.slnx --verify-no-changes --no-restore --verbosity minimal || return
  _agent_step "format install tests" format "$_AGENT_INSTALL_TESTS" --verify-no-changes --no-restore --verbosity minimal || return
  _agent_step "build" build Mashkif.Agent.slnx -c Release --no-restore -warnaserror --disable-build-servers || return
  _agent_step "build install tests" build "$_AGENT_INSTALL_TESTS" -c Release --no-restore -warnaserror --disable-build-servers
}

_agent_phase_msi() {
  local msi
  msi="$(_agent_msi_path)"
  _agent_step "msi" build installer/Mashkif.Installer.wixproj -c Release --no-restore -warnaserror --disable-build-servers || return
  if [[ ! -s "$msi" ]]; then
    fail "the MSI build did not produce ${msi#"$MASHKIF_ROOT"/}"
    return "$MASHKIF_EXIT_FAILED"
  fi
  log "  MSI   ${msi#"$MASHKIF_ROOT"/} ($(wc -c <"$msi") bytes)"
  _agent_check_msi_compile_items
}

_agent_phase_exe() {
  _agent_build_bundle "exe" "$_AGENT_DIR/artifacts" "$1/bundle-ba"
}

_agent_phase_unit_tests() {
  local -a diagnostics
  mapfile -t diagnostics < <(_agent_test_diagnostics "$1" unit "$_AGENT_UNIT_TEST_HANG_TIMEOUT")
  _agent_step "test" test --solution Mashkif.Agent.slnx -c Release --no-build "${diagnostics[@]}"
}

_agent_may_install() {
  [[ "${GITHUB_ACTIONS:-}" == true && "${RUNNER_ENVIRONMENT:-}" == github-hosted ]]
}

_agent_phase_upgrade_installers() {
  local scratch="$1" msi exe he_msi upgrade_root program_data
  if ! _agent_may_install; then
    log "  install tests: not run (GitHub-hosted runner only)"
    return 0
  fi
  if ! program_data="$(cygpath -u -F "$_AGENT_CSIDL_COMMON_APPDATA")"; then
    fail "cannot find the %ProgramData% folder; install tests refused"
    return "$MASHKIF_EXIT_ENV"
  fi
  if sc.exe query Mashkif >/dev/null 2>&1 || reg.exe query 'HKLM\SOFTWARE\Mashkif' >/dev/null 2>&1 ||
    [[ -e "$program_data/Mashkif" ]]; then
    fail "the runner already has a Mashkif service, registry key, or %ProgramData%\Mashkif; install tests refused"
    return "$MASHKIF_EXIT_ENV"
  fi

  msi="$(_agent_msi_path)"
  exe="$_AGENT_DIR/artifacts/exe/Mashkif-$(_agent_version)-x64.exe"
  he_msi="${msi%.msi}-he-IL.msi"
  if [[ ! -s "$exe" || ! -s "$he_msi" ]]; then
    fail "install tests need $exe and $he_msi"
    return "$MASHKIF_EXIT_FAILED"
  fi

  upgrade_root="$scratch/upgrade"
  _agent_step "upgrade msi (0.1.1)" build installer/Mashkif.Installer.wixproj -c Release --no-restore --no-incremental -warnaserror \
    --disable-build-servers -p:Version=0.1.1 "-p:ArtifactsRoot=$(_agent_windows_path "$upgrade_root")\\" || return
  if [[ ! -s "$upgrade_root/msi/Mashkif-0.1.1-x64.msi" ]]; then
    fail "the upgrade MSI build did not produce $upgrade_root/msi/Mashkif-0.1.1-x64.msi"
    return "$MASHKIF_EXIT_FAILED"
  fi
  _agent_build_bundle "upgrade exe (0.1.1)" "$upgrade_root" "$scratch/upgrade-bundle-ba" -p:Version=0.1.1
}

_agent_phase_install_tests() {
  _agent_may_install || return 0
  local scratch="$1" rc=0 msi line commands follower
  local -a diagnostics
  msi="$(_agent_msi_path)"
  MASHKIF_INSTALL_TEST_MSI="$(_agent_windows_path "$msi")"
  MASHKIF_INSTALL_TEST_HE_MSI="$(_agent_windows_path "${msi%.msi}-he-IL.msi")"
  MASHKIF_INSTALL_TEST_UPGRADE_MSI="$(_agent_windows_path "$scratch/upgrade/msi/Mashkif-0.1.1-x64.msi")"
  MASHKIF_INSTALL_TEST_EXE="$(_agent_windows_path "$_AGENT_DIR/artifacts/exe/Mashkif-$(_agent_version)-x64.exe")"
  MASHKIF_INSTALL_TEST_UPGRADE_EXE="$(_agent_windows_path "$scratch/upgrade/exe/Mashkif-0.1.1-x64.exe")"
  MASHKIF_TEST_UPGRADE_BUNDLE_BA="$(_agent_windows_path "$scratch/upgrade-bundle-ba")"
  export MASHKIF_INSTALL_TEST_MSI MASHKIF_INSTALL_TEST_HE_MSI MASHKIF_INSTALL_TEST_UPGRADE_MSI \
    MASHKIF_INSTALL_TEST_EXE MASHKIF_INSTALL_TEST_UPGRADE_EXE MASHKIF_TEST_UPGRADE_BUNDLE_BA
  mapfile -t diagnostics < <(_agent_test_diagnostics "$scratch" install "$_AGENT_INSTALL_TEST_HANG_TIMEOUT")
  commands="$scratch/install-commands.log"
  : >"$commands"
  tail -n +1 -s 0.2 -F "$commands" >&2 &
  follower=$!
  _agent_step "install tests" test --project "$_AGENT_INSTALL_TESTS" -c Release --no-build "${diagnostics[@]}" || rc=$?
  sleep 1
  kill "$follower" 2>/dev/null || true
  wait "$follower" 2>/dev/null || true
  if [[ -s "$scratch/measurements.txt" ]]; then
    while IFS= read -r line; do
      log "  measured: $line"
    done < <(tr -d '\r' <"$scratch/measurements.txt")
  fi
  return "$rc"
}
