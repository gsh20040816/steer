//go:build darwin && cgo

// SPDX-License-Identifier: GPL-3.0-or-later

package main

/*
#include <stdlib.h>
typedef const char cchar_t;
*/
import "C"
import (
	"unsafe"

	"github.com/gsh20040816/steer/go/internal/necore"
)

//export SteerNE_Invoke
func SteerNE_Invoke(requestJSON *C.cchar_t) *C.char {
	return C.CString(necore.InvokeJSON(C.GoString(requestJSON)))
}

//export SteerNE_TunnelStart
func SteerNE_TunnelStart(requestJSON *C.cchar_t) *C.char {
	return C.CString(necore.InvokeTunnelStartJSON(C.GoString(requestJSON)))
}

//export SteerNE_TunnelStop
func SteerNE_TunnelStop() *C.char {
	return C.CString(necore.InvokeTunnelStopJSON())
}

//export SteerNE_TunnelControl
func SteerNE_TunnelControl(requestJSON *C.cchar_t) *C.char {
	return C.CString(necore.InvokeTunnelControlJSON(C.GoString(requestJSON)))
}

//export SteerNE_TunnelUpdateInterface
func SteerNE_TunnelUpdateInterface(name *C.cchar_t, index C.int) {
	necore.DefaultTunnelManager.UpdateDefaultInterface(C.GoString(name), int(index))
}

//export SteerNE_Free
func SteerNE_Free(ptr *C.char) {
	if ptr != nil {
		C.free(unsafe.Pointer(ptr))
	}
}

func main() {}
