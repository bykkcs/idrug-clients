package retry

import (
	"context"
	"time"

	"github.com/xtls/xray-core/common/idrugpath"
)

// MobileDial keeps Xray's immediate second attempt and increasing delay,
// but never sleeps after the last failure or across tunnel generations.
func MobileDial(ctx context.Context, attempts int, stepMillis int, dial func() error) error {
	epoch, _, _ := idrugpath.Physical.Snapshot()
	var last error = ErrRetryFailed
	for i := 0; i < attempts; i++ {
		if err := ctx.Err(); err != nil {
			return err
		}
		if err := epoch.Err(); i > 0 && err != nil {
			return err
		}
		if last = dial(); last == nil {
			return nil
		}
		if i == 0 || i == attempts-1 {
			continue
		}
		timer := time.NewTimer(time.Duration(i*stepMillis) * time.Millisecond)
		select {
		case <-ctx.Done():
			timer.Stop()
			return ctx.Err()
		case <-epoch.Done():
			timer.Stop()
			return epoch.Err()
		case <-timer.C:
		}
	}
	return last
}
