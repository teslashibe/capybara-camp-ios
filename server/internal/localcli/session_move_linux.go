package localcli

import "errors"

// Session moves are a desktop feature; Linux builds copy instead of cloning.
func cloneFile(source, destination string) error { return errors.ErrUnsupported }
