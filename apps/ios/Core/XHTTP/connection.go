// iDrug Connections, adapted from Xray-core 1b1647cd9ddf (MPL-2.0).
// SPDX-License-Identifier: MPL-2.0

package splithttp

import (
	"io"
	"net"
	"sync"
	"time"

	"github.com/xtls/xray-core/common"
)

type splitConn struct {
	closeOnce  sync.Once
	upload     io.ReadCloser
	writer     io.WriteCloser
	reader     io.ReadCloser
	remoteAddr net.Addr
	localAddr  net.Addr
	onClose    func()
}

func (c *splitConn) Write(b []byte) (int, error) {
	return c.writer.Write(b)
}

func (c *splitConn) Read(b []byte) (int, error) {
	return c.reader.Read(b)
}

func (c *splitConn) Close() error {
	var err error
	c.closeOnce.Do(func() {
		err = common.Close(c.writer)
		common.Close(c.upload)
		if other := common.Close(c.reader); err == nil {
			err = other
		}
		if c.onClose != nil {
			c.onClose()
		}
	})
	return err
}

func (c *splitConn) LocalAddr() net.Addr {
	return c.localAddr
}

func (c *splitConn) RemoteAddr() net.Addr {
	return c.remoteAddr
}

func (c *splitConn) SetDeadline(t time.Time) error {
	readErr := c.SetReadDeadline(t)
	writeErr := c.SetWriteDeadline(t)
	if readErr != nil {
		return readErr
	}
	return writeErr
}

func (c *splitConn) SetReadDeadline(t time.Time) error {
	if r, ok := c.reader.(interface{ SetReadDeadline(time.Time) error }); ok {
		return r.SetReadDeadline(t)
	}
	return nil
}

func (c *splitConn) SetWriteDeadline(t time.Time) error {
	if w, ok := c.writer.(interface{ SetWriteDeadline(time.Time) error }); ok {
		return w.SetWriteDeadline(t)
	}
	return nil
}
