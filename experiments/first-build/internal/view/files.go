package view

import (
	"encoding/base64"
	"encoding/json"
	"errors"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// File is one element of a workload's files field, or of its placement's copy
// (plans/home-cluster.md, 1.2): a path, its content as text or as base64, a mode and an owner.
type File struct {
	Path   string  `json:"path"`
	Text   *string `json:"text"`
	Base64 *string `json:"base64"`
	Mode   string  `json:"mode"`
	User   *int64  `json:"user"`
}

// Content is the file's bytes: its text, or its base64 decoded. Plan refuses both and
// neither, and base64 that does not decode.
func (f File) Content() ([]byte, error) {
	switch {
	case f.Text != nil && f.Base64 != nil:
		return nil, errors.New("both text and base64 are set; a file has one")
	case f.Text != nil:
		return []byte(*f.Text), nil
	case f.Base64 != nil:
		b, err := base64.StdEncoding.Strict().DecodeString(*f.Base64)
		if err != nil {
			return nil, errors.New("base64 does not decode: " + err.Error())
		}
		return b, nil
	}
	return nil, errors.New("neither text nor base64 is set; a file has one")
}

// FFiles reads a workload's files; Files reads a placement's copy, by name.
func FFiles(kr kinds.KindRev, o store.Object) []File {
	fs := []File{}
	FJSON(kr, o, kinds.WorkloadFiles, &fs)
	return fs
}

func Files(kr kinds.KindRev, o store.Object) []File {
	fs := []File{}
	JSON(kr, o, "files", &fs)
	return fs
}

// nodeFiles is a placement's files as the node is sent them, with their content decoded. A
// file plan would have refused is sent as it reads, and the node refuses it in turn
// (nodeproto.CheckFiles); one whose content cannot be decoded is sent empty, under a mode no
// file may have, so the node refuses that too and names its path.
func nodeFiles(fs []File) []nodeproto.File {
	out := []nodeproto.File{}
	for _, f := range fs {
		nf := nodeproto.File{Path: f.Path, User: -1, Content: []byte{}}
		if f.User != nil {
			nf.User = *f.User
		}
		mode := f.Mode
		if mode == "" {
			mode = "0444"
		}
		m, err := nodeproto.ParseFileMode(mode)
		if err != nil {
			m = -1
		}
		nf.Mode = m
		if b, err := f.Content(); err == nil {
			nf.Content = b
		} else {
			nf.Mode = -1
		}
		out = append(out, nf)
	}
	return out
}

// FilesSent is what a list of files adds to a node's assignment set as sent: their JSON, with
// each content as base64.
func FilesSent(fs []File) int {
	b, _ := json.Marshal(nodeFiles(fs))
	defer clear(b)
	return len(b)
}

// NodeFilesSent is, for each workload with an instance in the node's assignment set
// (Assignments), what its placement's files add to the set as sent, and the workload's name.
func NodeFilesSent(v store.View, k Kinds, node string) (map[ident.ID]int, map[ident.ID]string, error) {
	insts, err := v.ByIndex(k.Instance.Kind, kinds.StrValue(node))
	if err != nil {
		return nil, nil, err
	}
	sent, names := map[ident.ID]int{}, map[ident.ID]string{}
	for _, in := range insts {
		if in.State != store.Live || Str(k.Instance, in, "state") != "placed" {
			continue
		}
		w, err := v.ObjectByID(ID(k.Instance, in, "workload"))
		if err != nil || w.State != store.Live {
			continue
		}
		if h := FStr(k.Workload, w, kinds.WorkloadHold); h != "" && h != "none" {
			continue
		}
		p, err := v.ObjectByID(ID(k.Instance, in, "placement"))
		if err != nil {
			continue
		}
		if fs := Files(k.Placement, p); len(fs) > 0 {
			sent[w.ID], names[w.ID] = FilesSent(fs), w.Name
		}
	}
	return sent, names, nil
}
