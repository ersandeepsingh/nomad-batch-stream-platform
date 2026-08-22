package model

import (
	"bytes"
	"io"
)

// bytesReader is a tiny helper so tests can call Load with an in-memory
// artifact. Kept in a non-test file only because it reads better than
// repeating bytes.NewReader at every call site.
func bytesReader(b []byte) io.Reader { return bytes.NewReader(b) }
