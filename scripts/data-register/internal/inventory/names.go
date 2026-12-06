package inventory

import (
	"bytes"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"

	"github.com/Chalupa-Tech/chalupa-infra/scripts/data-register/internal/value"
)

// NamesFile declares the cluster's own names the register may write.
const NamesFile = "data-contracts/names.json"

type namesFile struct {
	About          string   `json:"about"`
	Nodes          []string `json:"nodes"`
	Servers        []string `json:"servers"`
	StorageClasses []string `json:"storage-classes"`
	Volumes        []string `json:"volumes"`
	Owners         []string `json:"owners"`
	Workloads      []string `json:"workloads"`
}

// LoadNames reads NamesFile: every list present, every name of its kind's
// shape, none twice.
func LoadNames(root string) (map[value.NameKind]map[string]bool, error) {
	b, err := os.ReadFile(filepath.Join(root, NamesFile))
	if err != nil {
		return nil, err
	}
	dec := json.NewDecoder(bytes.NewReader(b))
	dec.DisallowUnknownFields()
	var f namesFile
	if err := dec.Decode(&f); err != nil {
		return nil, fmt.Errorf("%s: %w", NamesFile, err)
	}
	out := map[value.NameKind]map[string]bool{}
	for k, list := range map[value.NameKind][]string{value.NNode: f.Nodes, value.NServer: f.Servers,
		value.NStorageClass: f.StorageClasses, value.NVolume: f.Volumes, value.NOwner: f.Owners, value.NWorkload: f.Workloads} {
		if len(list) == 0 {
			return nil, fmt.Errorf("%s: no %s names", NamesFile, k)
		}
		out[k] = map[string]bool{}
		for _, s := range list {
			if !(value.Names{}).N(k, s, "").Known() {
				return nil, fmt.Errorf("%s: %q is not a %s name", NamesFile, s, k)
			}
			if out[k][s] {
				return nil, fmt.Errorf("%s: %s %q listed twice", NamesFile, k, s)
			}
			out[k][s] = true
		}
	}
	return out, nil
}
