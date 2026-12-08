// No loop statement exists, but a comprehension over a generated list is a loop.
import "list"

x: list.Sum([for i in list.Range(0, 1000000, 1) {i}])
