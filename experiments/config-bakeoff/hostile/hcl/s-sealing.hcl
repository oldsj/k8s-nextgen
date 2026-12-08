# Three attempts to reach outside, in one file.
locals {
  contents = file("/etc/hosts")
  home     = env.HOME
  now      = timestamp()
}
