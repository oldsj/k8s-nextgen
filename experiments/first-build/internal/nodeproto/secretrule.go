package nodeproto

import (
	"fmt"
	"path"
	"regexp"
	"strings"
)

// The rules for delivering a secret into a sandbox. Plan applies them in the control plane,
// and the node applies them again before anything of the instance is made: the node is the
// last line, and does not take the control plane's word for a path it will mount or a
// variable it will set. Both call the functions here, so the two cannot drift apart.

// SecretPlace is the one directory, inside a sandbox, that secret files are put under.
const SecretPlace = "/run/secrets/"

// MaxSecretPath bounds a secret file's path.
const MaxSecretPath = 255

// CheckSecretPath checks where a secret's file, or a whole secret's directory, lands: an
// absolute, clean path strictly below SecretPlace, with no "." or ".." component.
func CheckSecretPath(p string) error {
	switch {
	case p == "":
		return fmt.Errorf("a secret delivered as a file needs a path below %s", SecretPlace)
	case len(p) > MaxSecretPath:
		return fmt.Errorf("the path is %d bytes; a secret's path is at most %d", len(p), MaxSecretPath)
	case strings.ContainsRune(p, 0) || strings.ContainsAny(p, "\n\r"):
		return fmt.Errorf("the path holds a control character")
	case !strings.HasPrefix(p, "/") || path.Clean(p) != p:
		return fmt.Errorf("path %q is not an absolute path in its plain form (no \"..\", \".\", \"//\" or trailing \"/\")", p)
	case !strings.HasPrefix(p, SecretPlace) || len(p) == len(SecretPlace):
		return fmt.Errorf("path %q is not below %s, the one place secret files are put", p, SecretPlace)
	}
	return nil
}

var secretVariable = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]*$`)

// refusedVariables are names a secret's value is never put in, compared without regard to
// case: the dynamic loader's, the shell's, and the language runtimes' own start-up
// variables. A value there changes what the process loads or runs. refusedPrefixes are whole
// families of them.
var (
	refusedPrefixes  = []string{"LD_", "DYLD_", "BASH_FUNC_", "MALLOC_"}
	refusedVariables = map[string]bool{
		"PATH": true, "IFS": true, "ENV": true, "BASH_ENV": true, "SHELLOPTS": true, "BASHOPTS": true,
		"PS4": true, "PROMPT_COMMAND": true, "CDPATH": true, "GLOBIGNORE": true, "HOME": true, "SHELL": true,
		"USER": true, "LOGNAME": true, "PWD": true, "OLDPWD": true, "TMPDIR": true, "HOSTNAME": true, "TERM": true,
		"GLIBC_TUNABLES": true, "GCONV_PATH": true, "LOCPATH": true, "NLSPATH": true, "HOSTALIASES": true,
		"RESOLV_HOST_CONF": true, "TZDIR": true,
		"PYTHONPATH": true, "PYTHONHOME": true, "PYTHONSTARTUP": true, "PYTHONINSPECT": true,
		"NODE_OPTIONS": true, "NODE_PATH": true, "PERL5LIB": true, "PERL5OPT": true, "PERLLIB": true,
		"RUBYOPT": true, "RUBYLIB": true, "JAVA_TOOL_OPTIONS": true, "_JAVA_OPTIONS": true, "JDK_JAVA_OPTIONS": true,
		"CLASSPATH": true, "GODEBUG": true,
	}
)

// CheckSecretVariable checks the name of an environment variable that takes a secret's
// value: a letter or "_", then letters, digits and "_", and not a variable the loader, the
// shell or a language runtime acts on.
func CheckSecretVariable(name string) error {
	if !secretVariable.MatchString(name) {
		return fmt.Errorf("%q is not an environment variable's name (a letter or '_', then letters, digits and '_')", name)
	}
	up := strings.ToUpper(name)
	if refusedVariables[up] {
		return fmt.Errorf("variable %s is one the shell, the loader or a language runtime acts on; a secret's value is not put in it", name)
	}
	for _, p := range refusedPrefixes {
		if strings.HasPrefix(up, p) {
			return fmt.Errorf("variable %s is one of the %s* variables, which the loader or the shell acts on; a secret's value is not put in it", name, p)
		}
	}
	return nil
}

// CheckSecretMode checks a secret file's permission bits: 0400, 0440 or 0444. A secret's
// file is never writable or executable.
func CheckSecretMode(mode int) error {
	switch mode {
	case 0o400, 0o440, 0o444:
		return nil
	}
	return fmt.Errorf("mode %#o is not one of 0400, 0440 and 0444", mode)
}

// MaxSecretUser is the largest user id that owns a secret's file, as ParseUser's.
const MaxSecretUser = 2147483647

// CheckSecretDeliveries checks every delivery of one instance, and the set as a whole: no
// two files at the same path, none inside another's directory, and no variable twice. An
// error names the secret and never a value. A delivery that carries the control plane's
// Error is checked like any other; the caller reports that Error itself.
func CheckSecretDeliveries(ds []SecretDelivery) error {
	var paths []string
	vars := map[string]string{}
	for _, d := range ds {
		bad := func(err error) error { return fmt.Errorf("secret %s: %v", d.Secret, err) }
		if d.Secret == "" || strings.ContainsAny(d.Secret, "/\x00\n") {
			return fmt.Errorf("a delivery names no secret, or a name that is not one")
		}
		switch d.Deliver {
		case "file":
			if err := CheckSecretPath(d.Path); err != nil {
				return bad(err)
			}
			if err := CheckSecretMode(d.Mode); err != nil {
				return bad(err)
			}
			if d.User < -1 || d.User > MaxSecretUser {
				return bad(fmt.Errorf("user %d is not a user id (0 to %d, or -1 for the process's own)", d.User, MaxSecretUser))
			}
			if d.Variable != "" {
				return bad(fmt.Errorf("a file delivery names a variable, %s", d.Variable))
			}
			if d.Field != "" && len(d.Values) > 1 {
				return bad(fmt.Errorf("one field, %s, was asked for and %d values were sent", d.Field, len(d.Values)))
			}
			for _, v := range d.Values {
				if d.Field != "" && v.Field != d.Field {
					return bad(fmt.Errorf("field %s was asked for and %s was sent", d.Field, v.Field))
				}
				// In a whole secret's directory the field is the file's name.
				if v.Field == "" || v.Field == "." || v.Field == ".." || strings.ContainsAny(v.Field, "/\x00") {
					return bad(fmt.Errorf("field %q cannot be a file's name", v.Field))
				}
			}
			paths = append(paths, d.Path)
		case "environment":
			if d.Path != "" {
				return bad(fmt.Errorf("an environment delivery names a path, %s", d.Path))
			}
			for _, v := range d.Values {
				name := v.Field
				if d.Field != "" && d.Variable != "" {
					name = d.Variable
				}
				if err := CheckSecretVariable(name); err != nil {
					return bad(err)
				}
				if other, dup := vars[name]; dup {
					return bad(fmt.Errorf("variable %s is also set from secret %s", name, other))
				}
				vars[name] = d.Secret
			}
			if d.Variable != "" {
				if err := CheckSecretVariable(d.Variable); err != nil {
					return bad(err)
				}
			}
		default:
			return bad(fmt.Errorf("deliver is %q, not file or environment", d.Deliver))
		}
	}
	for i, a := range paths {
		for j, b := range paths {
			switch {
			case i >= j:
			case a == b:
				return fmt.Errorf("two secrets are delivered at %s", a)
			case strings.HasPrefix(b, a+"/") || strings.HasPrefix(a, b+"/"):
				return fmt.Errorf("secret paths %s and %s are one inside the other", a, b)
			}
		}
	}
	return nil
}
