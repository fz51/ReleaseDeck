package main

import (
	"bytes"
	"errors"
	"io"
	"strings"
	"testing"
)

type badInput struct{}

func (badInput) Read([]byte) (int, error) { return 0, errors.New("private path must not be printed") }
func TestSingleBoundedRequest(t *testing.T) {
	for _, test := range []struct {
		input io.Reader
		want  string
	}{
		{strings.NewReader(`{}`), `{"v":1,"ok":false,"error":"invalid"}`},
		{strings.NewReader(`{} {}`), `{"v":1,"ok":false,"error":"invalid"}`},
		{strings.NewReader(strings.Repeat(" ", 65537)), `{"v":1,"ok":false,"error":"invalid"}`},
		{badInput{}, `{"v":1,"ok":false,"error":"unavailable"}`},
	} {
		var output bytes.Buffer
		run(test.input, &output)
		if output.String() != test.want {
			t.Fatalf("unexpected output: %q", output.String())
		}
	}
}
