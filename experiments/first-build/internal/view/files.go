package view

import (
	"crypto/sha256"
	"encoding/base32"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// File is one element of a workload's files field, or of its placement's copy
// (plans/home-cluster.md, 1.2): a path, its content as text or as base64, a mode and an owner.
//
// Since release 11 (plans/release-11.md, decisions 4 and 11) a file the turn has stored holds
// no bytes: Stored names its file_content in the workload's tenant and Size is its decoded
// bytes. A file stored before release 11 keeps its text or base64, and every reader takes both.
type File struct {
	Path   string  `json:"path"`
	Text   *string `json:"text"`
	Base64 *string `json:"base64"`
	Mode   string  `json:"mode"`
	User   *int64  `json:"user"`
	Stored *string `json:"content"`
	Size   *int64  `json:"size"`
}

// IsStored says whether the file refers to a stored content in place of holding its bytes.
func (f File) IsStored() bool { return f.Stored != nil && *f.Stored != "" }

// Bytes is the file's decoded size: its Size when stored, else its content's length.
func (f File) Bytes() int {
	if f.IsStored() {
		if f.Size != nil {
			return int(*f.Size)
		}
		return 0
	}
	b, _ := f.Content()
	return len(b)
}

// Content is the file's bytes: its text, or its base64 decoded. Plan refuses both and
// neither, and base64 that does not decode. A stored file's bytes are its content's
// (StoredContent).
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

// contentName is base32 in lower case without padding: a SHA-256 is 52 characters, a valid
// object name (plans/release-11.md, decision 3).
var contentName = base32.StdEncoding.WithPadding(base32.NoPadding)

// ContentName is the name of the file_content that holds b, and b's SHA-256 in hex.
func ContentName(b []byte) (name, sum string) {
	s := sha256.Sum256(b)
	return strings.ToLower(contentName.EncodeToString(s[:])), hex.EncodeToString(s[:])
}

// ContentSum is the SHA-256 in hex that a content's name encodes, or "" when the name is not one.
func ContentSum(name string) string {
	s, err := contentName.DecodeString(strings.ToUpper(name))
	if err != nil || len(s) != sha256.Size {
		return ""
	}
	return hex.EncodeToString(s)
}

// A file_content is read by the release as a whole (kinds.namedReads): any change to the kind
// is refused, so its fields are read here by name.
var (
	contentSHA256 = kinds.ReadField{Kind: "file_content", Name: "sha256"}
	contentSize   = kinds.ReadField{Kind: "file_content", Name: "size"}
	contentText   = kinds.ReadField{Kind: "file_content", Name: "text"}
	contentBase64 = kinds.ReadField{Kind: "file_content", Name: "base64"}
)

// ContentFacts is a file_content's digest in hex and its size, read without its bytes.
func ContentFacts(kr kinds.KindRev, o store.Object) (sum string, size int64) {
	return FStr(kr, o, contentSHA256), FInt(kr, o, contentSize)
}

// ContentBytes is a file_content's bytes: its base64 decoded when it holds base64, else its
// text. A content whose bytes are not its size is refused.
func ContentBytes(kr kinds.KindRev, o store.Object) ([]byte, error) {
	b := []byte(FStr(kr, o, contentText))
	if s := FStr(kr, o, contentBase64); s != "" {
		var err error
		if b, err = base64.StdEncoding.Strict().DecodeString(s); err != nil {
			return nil, fmt.Errorf("file_content %s: base64 does not decode: %w", o.Name, err)
		}
	}
	if n := FInt(kr, o, contentSize); int64(len(b)) != n {
		return nil, fmt.Errorf("file_content %s holds %d bytes, and its size is %d", o.Name, len(b), n)
	}
	return b, nil
}

// StoredContent is the bytes of the live file_content named name in the tenant: a reference
// resolves in the referrer's own tenant, and never outside it (plans/release-11.md, decision 2).
func StoredContent(v store.View, root, tenant ident.ID, name string) ([]byte, error) {
	kr, err := v.Kind(root, "file_content")
	if err != nil {
		return nil, err
	}
	o, err := v.Object(tenant, kr.Kind, name)
	if err != nil {
		return nil, fmt.Errorf("file_content %s: %w", name, err)
	}
	return ContentBytes(kr, o)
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

// nodeFiles is a placement's files as the node is sent them. A file plan would have refused is
// sent as it reads, and the node refuses it in turn (nodeproto.CheckFiles); one whose content
// cannot be decoded is sent empty, under a mode no file may have, so the node refuses that too
// and names its path. A stored file (release 11, F1) is sent by its digest and size with no
// content, and no content is read here (F2): the session reads it in the workload's tenant for
// an agent below node protocol 15, and answers an agent at 15 that asks for it
// (internal/session, files.go). A file stored before release 11 is sent with its bytes, as
// release 10 sent it, at every version. A stored file whose reference is not a content's name
// is sent as one that does not decode.
func nodeFiles(fs []File) []nodeproto.File {
	out := []nodeproto.File{}
	for _, f := range fs {
		nf := nodeFile(f)
		if f.IsStored() {
			if sum := ContentSum(*f.Stored); sum != "" && f.Size != nil && *f.Size >= 0 {
				nf.Digest = &nodeproto.FileDigest{SHA256: sum, Size: *f.Size}
			} else {
				nf.Mode = -1
			}
		} else if b, err := f.Content(); err == nil {
			nf.Content = b
		} else {
			nf.Mode = -1
		}
		out = append(out, nf)
	}
	return out
}

// ContentOf is the name of the file_content whose SHA-256 is sum, as 64 lower-case hex digits:
// the name ContentName gives the bytes. It is "" when sum is not such a digest.
func ContentOf(sum string) string {
	s, err := hex.DecodeString(sum)
	if err != nil || len(s) != sha256.Size || hex.EncodeToString(s) != sum {
		return ""
	}
	return strings.ToLower(contentName.EncodeToString(s))
}

// nodeFile is one file as the node is sent it, without its content.
func nodeFile(f File) nodeproto.File {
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
	return nf
}

// FilesSent is what a list of files adds to a node's assignment set as sent: their JSON, with
// each content as base64. A stored file counts by its size, so no content is read.
func FilesSent(fs []File) int {
	shell, n := make([]nodeproto.File, 0, len(fs)), 0
	for _, f := range fs {
		shell = append(shell, nodeFile(f))
		n += base64.StdEncoding.EncodedLen(f.Bytes())
	}
	b, _ := json.Marshal(shell)
	return len(b) + n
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
