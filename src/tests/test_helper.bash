# Shared helpers, loaded with `load test_helper`.

# Runs the script at $1 the way a CircleCI `run` step does: in its own
# process, under CircleCI's default shell options. Calling a sourced
# function through `run` instead turns errexit off, so a command that aborts
# the step in a real job would go unnoticed.
run_step() {
  run bash -eo pipefail "$1"
}
