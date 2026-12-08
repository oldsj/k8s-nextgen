module github.com/oldsj/k8s-nextgen/storefaults

go 1.26.0

require (
	github.com/hanwen/go-fuse/v2 v2.12.1
	github.com/oldsj/k8s-nextgen v0.0.0
	go.etcd.io/raft/v3 v3.7.0
	modernc.org/sqlite v1.64.0
)

// scripts/build.sh points this at an exported copy of experiments/first-build
// at FIRSTBUILD_REV, made with git archive outside the repository.
replace github.com/oldsj/k8s-nextgen => ../first-build
