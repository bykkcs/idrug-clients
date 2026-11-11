// Verify the clock actually compiled into an Android ARM64 Go runtime.
// Supports stripped Go c-shared ELF via pclntab + ELF RELA, and APK/AAB/AAR ZIPs.
package main

import (
	"archive/zip"
	"bytes"
	"debug/elf"
	"debug/gosym"
	"encoding/binary"
	"fmt"
	"io"
	"os"
	"strings"
)

func function(f *elf.File) (uint64, uint64, error) {
	if symbols, err := f.Symbols(); err == nil {
		for _, symbol := range symbols {
			if symbol.Name == "runtime.nanotime1" || symbol.Name == "runtime.nanotime1.abi0" {
				return symbol.Value, symbol.Value + symbol.Size, nil
			}
		}
	}
	// Go 1.27 c-shared leaves pcHeader.textStart zero and supplies runtime.text
	// through moduledata instead. Both pinned Go versions have the same six
	// slice fields before moduledata.text (offset 176 on a 64-bit target).
	relocations := make(map[uint64]uint64)
	for _, rel := range f.Sections {
		if rel.Type != elf.SHT_RELA {
			continue
		}
		b, _ := rel.Data()
		for i := 0; i+24 <= len(b); i += 24 {
			relocations[binary.LittleEndian.Uint64(b[i:])] = binary.LittleEndian.Uint64(b[i+16:])
		}
	}
	for _, section := range f.Sections {
		if section.Name != ".data.rel.ro" && section.Name != ".gopclntab" {
			continue
		}
		data, _ := section.Data()
		for start := 0; start < len(data); {
			pos := bytes.Index(data[start:], []byte{0xf1, 0xff, 0xff, 0xff, 0, 0, 4, 8})
			if pos < 0 {
				break
			}
			pos += start
			start = pos + 8
			if len(data)-pos < 72 {
				continue
			}
			pcln := data[pos:]
			textStart := binary.LittleEndian.Uint64(pcln[24:])
			header := section.Addr + uint64(pos)
			if relocated := relocations[header+24]; relocated != 0 {
				textStart = relocated
			}
			if textStart == 0 {
				for address, value := range relocations {
					if value == header && relocations[address+176] != 0 {
						textStart = relocations[address+176]
						break
					}
				}
			}
			text := f.Section(".text")
			if text == nil || textStart < text.Addr || textStart >= text.Addr+text.Size {
				continue
			}
			table, err := gosym.NewTable(nil, gosym.NewLineTable(pcln, textStart))
			if err != nil {
				continue
			}
			for _, fn := range table.Funcs {
				if fn.Name == "runtime.nanotime1" || fn.Name == "runtime.nanotime1.abi0" {
					return fn.Entry, fn.End, nil
				}
			}
		}
	}
	return 0, 0, fmt.Errorf("runtime.nanotime1 was not found; refusing an unverified native library")
}

func clockID(code []byte) (int, error) {
	id := 0
	for i := 0; i+4 <= len(code); i += 4 {
		word := binary.LittleEndian.Uint32(code[i:])
		value := 0
		switch word {
		case 0x320003e0, 0x52800020:
			value = 1 // ORR/MOV W0, #1
		case 0x32000be0, 0x528000e0:
			value = 7 // ORR/MOV W0, #7
		}
		if value != 0 {
			if id != 0 && id != value {
				return 0, fmt.Errorf("ambiguous runtime clock")
			}
			id = value
		}
	}
	if id == 0 {
		return 0, fmt.Errorf("unrecognized ARM64 runtime clock instruction")
	}
	return id, nil
}

func verify(name string, raw []byte) error {
	f, err := elf.NewFile(bytes.NewReader(raw))
	if err != nil {
		return err
	}
	defer f.Close()
	if f.Machine != elf.EM_AARCH64 {
		return fmt.Errorf("%s: unsupported ABI %v", name, f.Machine)
	}
	begin, end, err := function(f)
	if err != nil {
		return fmt.Errorf("%s: %w", name, err)
	}
	for _, section := range f.Sections {
		if section.Flags&elf.SHF_EXECINSTR == 0 || begin < section.Addr || end > section.Addr+section.Size {
			continue
		}
		data, err := section.Data()
		if err != nil {
			return err
		}
		id, err := clockID(data[begin-section.Addr : end-section.Addr])
		if err != nil {
			return err
		}
		fmt.Printf("%s: runtime.nanotime1=%#x clock_id=%d\n", name, begin, id)
		if id != 7 {
			return fmt.Errorf("%s: CLOCK_MONOTONIC excludes Android suspend; CLOCK_BOOTTIME required", name)
		}
		return nil
	}
	return fmt.Errorf("%s: runtime function is outside executable sections", name)
}

func run(path string) error {
	raw, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	if bytes.HasPrefix(raw, []byte{0x7f, 'E', 'L', 'F'}) {
		return verify(path, raw)
	}
	z, err := zip.NewReader(bytes.NewReader(raw), int64(len(raw)))
	if err != nil {
		return err
	}
	count := 0
	for _, file := range z.File {
		if !strings.Contains(file.Name, "arm64-v8a/") {
			continue
		}
		if !strings.HasSuffix(file.Name, "/libwg-go.so") && !strings.HasSuffix(file.Name, "/libgojni.so") && !strings.HasSuffix(file.Name, "/libidrugmihomo.so") {
			continue
		}
		reader, err := file.Open()
		if err != nil {
			return err
		}
		data, err := io.ReadAll(reader)
		reader.Close()
		if err != nil {
			return err
		}
		if err := verify(path+":"+file.Name, data); err != nil {
			return err
		}
		count++
	}
	if count == 0 {
		return fmt.Errorf("%s: no supported Go native libraries", path)
	}
	return nil
}

func main() {
	if len(os.Args) != 2 {
		fmt.Fprintln(os.Stderr, "Usage: verify-boottime ELF|APK|AAB|AAR")
		os.Exit(2)
	}
	if err := run(os.Args[1]); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
