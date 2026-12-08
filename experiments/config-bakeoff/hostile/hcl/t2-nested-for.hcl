# No loop statement exists, but nested for expressions multiply: 10^7 items here.
locals {
  ten = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9]
  big = [for a in local.ten : [for b in local.ten : [for c in local.ten : [for d in local.ten : [for e in local.ten : [for f in local.ten : [for g in local.ten : a + b + c + d + e + f + g]]]]]]]
}
