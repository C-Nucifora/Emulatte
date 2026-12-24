//go:build linux

package main

import (
	"encoding/binary"
	"path/filepath"
	"syscall"
	"unsafe"
)

// From linux/videodev2.h, for 64-bit userspace.
const (
	vidiocQueryctrl = 0xC0445624 // _IOWR('V', 36, struct v4l2_queryctrl)
	vidiocGExtCtrls = 0xC0205647 // _IOWR('V', 71, struct v4l2_ext_controls)
	ctrlFlagNext    = 0x80000000
)

func ioctlBytes(fd int, code uintptr, arg []byte) error {
	if _, _, errno := syscall.Syscall(syscall.SYS_IOCTL, uintptr(fd), code, uintptr(unsafe.Pointer(&arg[0]))); errno != 0 {
		return errno
	}
	return nil
}

// lensFacing makes the calls of LensFacingCtrl in Android's virtio-media
// camera HAL, one for one. Without the control the HAL crashes.
func lensFacing(fd int) (found bool, facing int64, err error) {
	var query [68]byte
	binary.LittleEndian.PutUint32(query[:], ctrlFlagNext)
	for range 32 {
		if err := ioctlBytes(fd, vidiocQueryctrl, query[:]); err != nil {
			if err == syscall.EINVAL {
				err = nil // there are no more controls
			}
			return false, 0, err
		}
		id := binary.LittleEndian.Uint32(query[:])
		if string(query[8:20]) == "LENS_FACING\x00" {
			var control [20]byte
			binary.LittleEndian.PutUint32(control[:], id)
			var controls [32]byte
			binary.LittleEndian.PutUint32(controls[4:], 1)
			*(*unsafe.Pointer)(unsafe.Pointer(&controls[24])) = unsafe.Pointer(&control[0])
			err := ioctlBytes(fd, vidiocGExtCtrls, controls[:])
			return true, int64(binary.LittleEndian.Uint64(control[12:])), err
		}
		binary.LittleEndian.PutUint32(query[:], id|ctrlFlagNext)
	}
	return false, 0, syscall.ELOOP
}

// cameras opens every V4L2 node as the HAL does and asks which way it looks.
func cameras(out msg) {
	out["module"] = mediaModule
	nodes, _ := filepath.Glob("/sys/class/video4linux/video*")
	list := []msg{}
	for _, node := range nodes {
		path := "/dev/" + filepath.Base(node)
		special(node, path)
		camera := msg{"node": filepath.Base(node), "name": value(node + "/name")}
		fd, err := syscall.Open(path, syscall.O_RDWR, 0)
		if err == nil {
			camera["found"], camera["facing"], err = lensFacing(fd)
			syscall.Close(fd)
		}
		if err != nil {
			camera["error"] = err.Error()
		}
		list = append(list, camera)
	}
	out["cameras"] = list
}
