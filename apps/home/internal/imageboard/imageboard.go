// Package imageboard binds optional router capabilities to the exact board used
// by this ImageBuilder profile. An ordinary (non-image) package keeps the two
// original Cudy board IDs; image builds never inherit the other-board fallback.
package imageboard

var Target string // set only when linking the board-specific firmware binary
func Matches(actual string) bool {
	if Target != "" {
		return Target == actual
	}
	return actual == "cudy,wr3000s-v1" || actual == "cudy,wr3000s-v1-ubootmod"
}
