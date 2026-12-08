# HCL has no way to define a function, so recursion can only be tried as
# values that refer to each other.
locals {
  a = local.b
  b = local.a
}
