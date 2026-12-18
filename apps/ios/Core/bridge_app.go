//go:build !tunnel

package main

/*
#include <stdint.h>
*/
import "C"

import (
	"fmt"
	"runtime/debug"
	"unsafe"

	"github.com/xtls/xray-core/mobilejson"
)

//export DrugCompilePackage
func DrugCompilePackage(cfg unsafe.Pointer, cn C.int, res unsafe.Pointer, rn C.int, size *C.int) unsafe.Pointer {
	clearLastError()
	if cfg == nil || cn <= 0 || res == nil || rn <= 0 || size == nil {
		setLastErrorText("invalid compile package arguments")
		return nil
	}
	defer debug.FreeOSMemory()
	payload, err := mobilejson.CompilePackage(
		unsafe.Slice((*byte)(cfg), int(cn)),
		unsafe.Slice((*byte)(res), int(rn)),
	)
	if err != nil {
		setLastError(err)
		appendDiag("compilePackage failed: " + errorCategory(err))
		return nil
	}
	if len(payload) == 0 || len(payload) > 16<<20 {
		setLastErrorText(fmt.Sprintf("compiled package size out of range: %d", len(payload)))
		return nil
	}
	*size = C.int(len(payload))
	return C.CBytes(payload)
}

//export DrugCompile
func DrugCompile(data unsafe.Pointer, n C.int, size *C.int) unsafe.Pointer {
	clearLastError()
	if data == nil || n <= 0 || size == nil {
		setLastErrorText("invalid compile arguments")
		return nil
	}
	defer debug.FreeOSMemory()
	payload, err := mobilejson.Compile(unsafe.Slice((*byte)(data), int(n)))
	if err != nil {
		setLastError(err)
		appendDiag("compile failed: " + errorCategory(err))
		return nil
	}
	if len(payload) == 0 || len(payload) > 32<<20 {
		setLastErrorText(fmt.Sprintf("compiled config size out of range: %d", len(payload)))
		return nil
	}
	*size = C.int(len(payload))
	return C.CBytes(payload)
}

//export DrugGeoTables
func DrugGeoTables(ip unsafe.Pointer, ni C.int, site unsafe.Pointer, ns C.int, size *C.int) unsafe.Pointer {
	clearLastError()
	if ip == nil || site == nil || size == nil || ni <= 0 || ns <= 0 {
		setLastErrorText("invalid geo tables arguments")
		return nil
	}
	defer debug.FreeOSMemory()
	data, err := mobilejson.GeoTables(unsafe.Slice((*byte)(ip), int(ni)), unsafe.Slice((*byte)(site), int(ns)))
	if err != nil {
		setLastError(err)
		return nil
	}
	if len(data) > 12<<20 {
		setLastErrorText(fmt.Sprintf("geo tables size out of range: %d", len(data)))
		return nil
	}
	*size = C.int(len(data))
	return C.CBytes(data)
}
