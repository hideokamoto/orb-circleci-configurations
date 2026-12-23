# Shared helpers, loaded with `load test_helper`.

# Runs the script at $1 the way a CircleCI `run` step does: in its own
# process, under CircleCI's default shell options. Calling a sourced
# function through `run` instead turns errexit off, so a command that aborts
# the step in a real job would go unnoticed.
run_step() {
  run exec_step "$1"
}

# Same, without `run`. The script is passed as text because its entry guard
# skips the step when $0 contains "bats-core", which a checkout path can.
exec_step() {
  local script
  script="$(cat "$1")" || return
  bash -eo pipefail -c "${script}" exec_step
}
