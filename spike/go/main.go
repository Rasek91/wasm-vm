// Stage 1 spike: the Zig mini engine ported to GOOS=js GOARCH=wasm. Throwaway code.
//
// Go owns its (non-shared) linear memory, so the vCPU state and guest RAM live in a Go
// byte slice, and the JIT modules import Go's own exported memory. Go has no way to emit
// call_indirect into a foreign table, so blocks are called either through a go:wasmimport
// trampoline module (wasm -> wasm) or through syscall/js (js.Value.Invoke).
package main

import (
	"syscall/js"
	"unsafe"
)

type State struct {
	X    [32]uint64
	PC   uint64
	NZCV uint64
	Exit uint32
	IRQ  uint32
}

const (
	budgetExit = 0
	haltExit   = 1
	missExit   = 2
	undefExit  = 3

	haltPC        = 1
	cacheBits     = 14
	maxBlockInsns = 64
	loopFlag      = 1
	pollFlag      = 2

	stateOffset = 0
	ramOffset   = 1 << 20
	arenaSize   = 64 << 20
)

type entry struct {
	pc  uint32
	idx uint32
}

var (
	arena   = make([]byte, arenaSize)
	out     = make([]byte, 1<<20)
	pcs     = make([]uint32, 4096)
	ramBase uintptr
	cache   [1 << cacheBits]entry
	fns     []js.Value
)

//go:wasmimport jit call
func jitCall(idx, st int32) int32

//go:wasmexport arena_addr
func arenaAddr() (addr uint32) {
	addr = uint32(uintptr(unsafe.Pointer(&arena[0])))
	return
}

//go:wasmexport out_addr
func outAddr() (addr uint32) {
	addr = uint32(uintptr(unsafe.Pointer(&out[0])))
	return
}

//go:wasmexport pcs_addr
func pcsAddr() (addr uint32) {
	addr = uint32(uintptr(unsafe.Pointer(&pcs[0])))
	return
}

func state(vcpu int32) (st *State) {
	st = (*State)(unsafe.Pointer(&arena[stateOffset+int(vcpu)*512]))
	return
}

func guest(addr uint64) (pointer unsafe.Pointer) {
	pointer = unsafe.Add(unsafe.Pointer(&arena[ramOffset]), uintptr(uint32(addr)))
	return
}

func load64(addr uint64) (value uint64) {
	value = *(*uint64)(guest(addr))
	return
}

func store64(addr uint64, value uint64) {
	*(*uint64)(guest(addr)) = value
}

func fetch(pc uint64) (word uint32) {
	word = *(*uint32)(guest(pc))
	return
}

// decode

type op uint8

const (
	addOp op = iota
	addsOp
	subOp
	subsOp
	ldrOp
	strOp
	bOp
	bcondOp
	undefOp
)

type insn struct {
	op       op
	rd       uint32
	rn       uint32
	rm       uint32
	immForm  bool
	imm      uint64
	target   uint64
	cond     uint32
	setsFlag bool
	isSub    bool
}

func decode(pc uint64, word uint32) (i insn) {
	i.op = undefOp
	rd, rn, rm := word&31, (word>>5)&31, (word>>16)&31
	switch word >> 24 {
	case 0x91, 0xb1, 0xd1, 0xf1:
		if word&0x0080_0000 == 0 {
			imm := uint64((word >> 10) & 0xfff)
			if word&0x0040_0000 != 0 {
				imm <<= 12
			}
			i = insn{op: addSubOp(word >> 24), rd: rd, rn: rn, immForm: true, imm: imm}
		}
	case 0x8b, 0xab, 0xcb, 0xeb:
		if word&0x00e0_0000 == 0 {
			i = insn{op: addSubOp(word >> 24), rd: rd, rn: rn, rm: rm, imm: uint64((word >> 10) & 63)}
		}
	case 0xf9:
		offset := uint64((word>>10)&0xfff) * 8
		switch (word >> 22) & 3 {
		case 1:
			i = insn{op: ldrOp, rd: rd, rn: rn, imm: offset}
		case 0:
			i = insn{op: strOp, rd: rd, rn: rn, imm: offset}
		}
	case 0x14, 0x15, 0x16, 0x17:
		imm26 := int64(int32(word<<6) >> 6)
		i = insn{op: bOp, target: pc + uint64(imm26*4)}
	case 0x54:
		if word&0x10 == 0 {
			imm19 := int64(int32(word<<8) >> 13)
			i = insn{op: bcondOp, cond: word & 15, target: pc + uint64(imm19*4)}
		}
	}
	i.setsFlag = i.op == addsOp || i.op == subsOp
	i.isSub = i.op == subOp || i.op == subsOp
	return
}

func addSubOp(top uint32) (o op) {
	o = [4]op{addOp, addsOp, subOp, subsOp}[(top>>5)&3]
	return
}

func b2u(b bool) (u uint64) {
	if b {
		u = 1
	}
	return
}

func flagsSub(a, b, r uint64) (nzcv uint64) {
	nzcv = (r>>63)<<31 | b2u(r == 0)<<30 | b2u(a >= b)<<29 | (((a^b)&(a^r))>>63)<<28
	return
}

func flagsAdd(a, b, r uint64) (nzcv uint64) {
	nzcv = (r>>63)<<31 | b2u(r == 0)<<30 | b2u(r < a)<<29 | ((^(a^b)&(a^r))>>63)<<28
	return
}

func condHolds(cond uint32, nzcv uint64) (holds bool) {
	n, z, c, v := nzcv>>31&1 != 0, nzcv>>30&1 != 0, nzcv>>29&1 != 0, nzcv>>28&1 != 0
	switch cond >> 1 {
	case 0:
		holds = z
	case 1:
		holds = c
	case 2:
		holds = n
	case 3:
		holds = v
	case 4:
		holds = c && !z
	case 5:
		holds = n == v
	case 6:
		holds = !z && n == v
	default:
		holds = true
	}
	if cond&1 != 0 && cond != 15 {
		holds = !holds
	}
	return
}

// interpreter

//go:wasmexport interp_run
func interpRun(vcpu int32, maxSteps int64) (steps int64) {
	st := state(vcpu)
	pc, nzcv, x := st.PC, st.NZCV, &st.X
	st.Exit = budgetExit
	for ; steps < maxSteps; steps++ {
		i := decode(pc, fetch(pc))
		pc += 4
		switch i.op {
		case addOp, addsOp, subOp, subsOp:
			var a, b uint64
			if i.immForm || i.rn != 31 {
				a = x[i.rn]
			}
			if i.immForm {
				b = i.imm
			} else if i.rm != 31 {
				b = x[i.rm] << i.imm
			}
			r := a + b
			if i.isSub {
				r = a - b
			}
			if i.setsFlag && i.isSub {
				nzcv = flagsSub(a, b, r)
			} else if i.setsFlag {
				nzcv = flagsAdd(a, b, r)
			}
			if i.rd != 31 || (i.immForm && !i.setsFlag) {
				x[i.rd] = r
			}
		case ldrOp:
			value := load64(x[i.rn] + i.imm)
			if i.rd != 31 {
				x[i.rd] = value
			}
		case strOp:
			var value uint64
			if i.rd != 31 {
				value = x[i.rd]
			}
			store64(x[i.rn]+i.imm, value)
		case bOp:
			if i.target == pc-4 {
				pc -= 4
				st.Exit = haltExit
				steps++
				st.PC, st.NZCV = pc, nzcv
				return
			}
			pc = i.target
		case bcondOp:
			if condHolds(i.cond, nzcv) {
				pc = i.target
			}
		default:
			pc -= 4
			st.Exit = undefExit
			st.PC, st.NZCV = pc, nzcv
			return
		}
	}
	st.PC, st.NZCV = pc, nzcv
	return
}

// JIT dispatcher

func slot(pc uint32) (e *entry) {
	e = &cache[(pc>>2)&(1<<cacheBits-1)]
	return
}

//go:wasmexport jit_reset
func jitReset() {
	cache = [1 << cacheBits]entry{}
}

// path 0: go:wasmimport trampoline, path 1: syscall/js Invoke
//
//go:wasmexport jit_run
func jitRun(vcpu int32, maxBlocks int64, path int32) (blocks int64) {
	st := state(vcpu)
	stAddr := int32(uintptr(unsafe.Pointer(st)))
	pc := uint32(st.PC)
	st.Exit = budgetExit
	for ; blocks < maxBlocks; blocks++ {
		e := slot(pc)
		if e.pc != pc || e.idx == 0 {
			st.Exit = missExit
			break
		}
		if path == 0 {
			pc = uint32(jitCall(int32(e.idx), stAddr))
		} else {
			pc = uint32(fns[e.idx].Invoke(stAddr).Int())
		}
		if pc == haltPC {
			st.Exit = haltExit
			blocks++
			return
		}
	}
	st.PC = uint64(pc)
	return
}

//go:wasmexport call_bench
func callBench(vcpu int32, idx int32, n int32, path int32) (sum int32) {
	stAddr := int32(uintptr(unsafe.Pointer(state(vcpu))))
	for range n {
		if path == 0 {
			sum += jitCall(idx, stAddr)
		} else {
			sum += int32(fns[idx].Invoke(stAddr).Int())
		}
	}
	return
}

// resolves table entries to js.Values for the syscall/js path
//
//go:wasmexport jit_bind
func jitBind(tableBase int32, count int32) {
	table := js.Global().Get("jitTable")
	for len(fns) < int(tableBase+count) {
		fns = append(fns, js.Undefined())
	}
	for k := range count {
		fns[tableBase+k] = table.Call("get", tableBase+k)
	}
}

//go:wasmexport jit_discover
func jitDiscover(pc uint32, maxCount uint32) (n uint32) {
	pcs[0] = pc
	n = 1
	for i := uint32(0); i < n && n < maxCount; i++ {
		p := pcs[i]
		for range maxBlockInsns {
			in := decode(uint64(p), fetch(uint64(p)))
			p += 4
			if in.op == bcondOp {
				n = addPC(n, maxCount, p)
			}
			if in.op == bOp || in.op == bcondOp {
				n = addPC(n, maxCount, uint32(in.target))
				break
			}
			if in.op == undefOp {
				break
			}
		}
	}
	return
}

func addPC(n uint32, maxCount uint32, pc uint32) (count uint32) {
	count = n
	if n >= maxCount {
		return
	}
	for _, p := range pcs[:n] {
		if p == pc {
			return
		}
	}
	if e := slot(pc); e.pc == pc && e.idx != 0 {
		return
	}
	pcs[n] = pc
	count = n + 1
	return
}

// JIT emitter

type emitter struct {
	buf []byte
}

func (emitter *emitter) byte(b byte) {
	emitter.buf = append(emitter.buf, b)
}

func (emitter *emitter) bytes(bs ...byte) {
	emitter.buf = append(emitter.buf, bs...)
}

func (emitter *emitter) uleb(v uint64) {
	for {
		b := byte(v & 0x7f)
		v >>= 7
		if v == 0 {
			emitter.byte(b)
			return
		}
		emitter.byte(b | 0x80)
	}
}

func (emitter *emitter) sleb(v int64) {
	for {
		b := byte(v & 0x7f)
		v >>= 7
		if (v == 0 && b&0x40 == 0) || (v == -1 && b&0x40 != 0) {
			emitter.byte(b)
			return
		}
		emitter.byte(b | 0x80)
	}
}

func (emitter *emitter) reserve() (at int) {
	at = len(emitter.buf)
	emitter.bytes(0, 0, 0, 0, 0)
	return
}

func (emitter *emitter) patch(at int) {
	v := uint32(len(emitter.buf) - at - 5)
	for k := range 5 {
		b := byte(v & 0x7f)
		if k < 4 {
			b |= 0x80
		}
		emitter.buf[at+k] = b
		v >>= 7
	}
}

func (emitter *emitter) local(o byte, idx uint32) {
	emitter.byte(o)
	emitter.uleb(uint64(idx))
}

func (emitter *emitter) i64c(v uint64) {
	emitter.byte(0x42)
	emitter.sleb(int64(v))
}

func (emitter *emitter) i32c(v uint32) {
	emitter.byte(0x41)
	emitter.sleb(int64(int32(v)))
}

func (emitter *emitter) mem(o byte, alignLog2 byte, offset uint64) {
	emitter.bytes(o, alignLog2)
	emitter.uleb(offset)
}

const (
	stLocal   = 0
	nzcvLocal = 33
	aLocal    = 34
	bLocal    = 35
	rLocal    = 36
	pcLocal   = 37
)

func regLocal(r uint32) (idx uint32) {
	idx = 1 + r
	return
}

func bit(r uint32) (mask uint32) {
	mask = 1 << r
	return
}

//go:wasmexport jit_emit
func jitEmit(count uint32, tableBase uint32, flags uint32) (length uint32) {
	ramBase = uintptr(unsafe.Pointer(&arena[ramOffset]))
	e := &emitter{buf: out[:0]}
	e.bytes(0, 'a', 's', 'm', 1, 0, 0, 0)

	// type: (func (param i32) (result i32))
	e.byte(1)
	at := e.reserve()
	e.bytes(1, 0x60, 1, 0x7f, 1, 0x7f)
	e.patch(at)

	// imports: Go's own memory (not shared), the JS table
	e.byte(2)
	at = e.reserve()
	e.uleb(2)
	e.bytes(1, 'e', 1, 'm', 0x02, 0x00, 0)
	e.bytes(1, 'e', 1, 't', 0x01, 0x70, 0x00, 0)
	e.patch(at)

	e.byte(3)
	at = e.reserve()
	e.uleb(uint64(count))
	for range count {
		e.byte(0)
	}
	e.patch(at)

	e.byte(9)
	at = e.reserve()
	e.bytes(1, 0)
	e.i32c(tableBase)
	e.byte(0x0b)
	e.uleb(uint64(count))
	for k := range count {
		e.uleb(uint64(k))
	}
	e.patch(at)

	e.byte(10)
	at = e.reserve()
	e.uleb(uint64(count))
	for k := range count {
		emitBlock(e, pcs[k], flags)
		*slot(pcs[k]) = entry{pc: pcs[k], idx: tableBase + k}
	}
	e.patch(at)
	length = uint32(len(e.buf))
	return
}

func emitBlock(e *emitter, start uint32, flags uint32) {
	var insns [maxBlockInsns]insn
	n := 0
	var used, written uint32
	var flagsRead, flagsWritten bool
	pc := start
decodeLoop:
	for n < maxBlockInsns {
		i := decode(uint64(pc), fetch(uint64(pc)))
		if i.op == undefOp {
			break
		}
		insns[n] = i
		n++
		pc += 4
		switch i.op {
		case addOp, addsOp, subOp, subsOp:
			if i.immForm || i.rn != 31 {
				used |= bit(i.rn)
			}
			if !i.immForm && i.rm != 31 {
				used |= bit(i.rm)
			}
			flagsWritten = flagsWritten || i.setsFlag
			if i.rd != 31 || (i.immForm && !i.setsFlag) {
				written |= bit(i.rd)
			}
		case ldrOp:
			used |= bit(i.rn)
			if i.rd != 31 {
				written |= bit(i.rd)
			}
		case strOp:
			used |= bit(i.rn)
			if i.rd != 31 {
				used |= bit(i.rd)
			}
		case bcondOp:
			flagsRead = flagsRead || !flagsWritten
			break decodeLoop
		default:
			break decodeLoop
		}
	}
	last := insn{op: undefOp}
	if n > 0 {
		last = insns[n-1]
	}
	bodyLen := n
	if last.op == bOp || last.op == bcondOp {
		bodyLen = n - 1
	}
	fall := start + uint32(n)*4
	isLoop := flags&loopFlag != 0 && last.op == bcondOp && uint32(last.target) == start
	if isLoop {
		used |= written
		flagsRead = flagsRead || flagsWritten
	}

	at := e.reserve()
	e.bytes(2, 36, 0x7e, 1, 0x7f)
	for r := range uint32(32) {
		if used&bit(r) != 0 {
			e.local(0x20, stLocal)
			e.mem(0x29, 3, uint64(r*8))
			e.local(0x21, regLocal(r))
		}
	}
	if flagsRead {
		e.local(0x20, stLocal)
		e.mem(0x29, 3, 264)
		e.local(0x21, nzcvLocal)
	}
	if isLoop {
		e.bytes(0x02, 0x7f, 0x03, 0x40)
		if flags&pollFlag != 0 {
			e.local(0x20, stLocal)
			e.byte(0xfe)
			e.mem(0x10, 2, 276)
			e.bytes(0x04, 0x40)
			e.i32c(start)
			e.bytes(0x0c, 2, 0x0b)
		}
	}
	for _, i := range insns[:bodyLen] {
		emitInsn(e, i)
	}
	switch {
	case isLoop:
		emitCond(e, last.cond)
		e.bytes(0x0d, 0, 0x0b)
		e.i32c(fall)
		e.byte(0x0b)
	case last.op == bcondOp:
		e.i32c(uint32(last.target))
		e.i32c(fall)
		emitCond(e, last.cond)
		e.byte(0x1b)
	case last.op == bOp && uint32(last.target) == start+uint32(bodyLen)*4:
		e.local(0x20, stLocal)
		e.i64c(last.target)
		e.mem(0x37, 3, 256)
		e.i32c(haltPC)
	case last.op == bOp:
		e.i32c(uint32(last.target))
	default:
		e.i32c(fall)
	}
	e.local(0x21, pcLocal)
	for r := range uint32(32) {
		if written&bit(r) != 0 {
			e.local(0x20, stLocal)
			e.local(0x20, regLocal(r))
			e.mem(0x37, 3, uint64(r*8))
		}
	}
	if flagsWritten {
		e.local(0x20, stLocal)
		e.local(0x20, nzcvLocal)
		e.mem(0x37, 3, 264)
	}
	e.local(0x20, pcLocal)
	e.byte(0x0b)
	e.patch(at)
}

func emitCond(e *emitter, cond uint32) {
	switch cond {
	case 0, 1:
		e.local(0x20, nzcvLocal)
		e.i64c(1 << 30)
		e.bytes(0x83, 0x50)
		if cond == 0 {
			e.byte(0x45)
		}
	default:
		e.i32c(1)
	}
}

func pushReg(e *emitter, r uint32, sp bool) {
	if r == 31 && !sp {
		e.i64c(0)
	} else {
		e.local(0x20, regLocal(r))
	}
}

func emitInsn(e *emitter, i insn) {
	switch i.op {
	case addOp, addsOp, subOp, subsOp:
		pushReg(e, i.rn, i.immForm)
		if i.setsFlag {
			e.local(0x22, aLocal)
		}
		if i.immForm {
			e.i64c(i.imm)
		} else {
			pushReg(e, i.rm, false)
			if i.imm != 0 {
				e.i64c(i.imm)
				e.byte(0x86)
			}
		}
		if i.setsFlag {
			e.local(0x22, bLocal)
		}
		if i.isSub {
			e.byte(0x7d)
		} else {
			e.byte(0x7c)
		}
		if i.setsFlag {
			e.local(0x22, rLocal)
		}
		if i.rd != 31 || (i.immForm && !i.setsFlag) {
			e.local(0x21, regLocal(i.rd))
		} else {
			e.byte(0x1a)
		}
		if i.setsFlag {
			emitFlags(e, i.isSub)
		}
	case ldrOp:
		e.local(0x20, regLocal(i.rn))
		e.byte(0xa7)
		e.mem(0x29, 3, uint64(ramBase)+i.imm)
		if i.rd != 31 {
			e.local(0x21, regLocal(i.rd))
		} else {
			e.byte(0x1a)
		}
	case strOp:
		e.local(0x20, regLocal(i.rn))
		e.byte(0xa7)
		pushReg(e, i.rd, false)
		e.mem(0x37, 3, uint64(ramBase)+i.imm)
	}
}

func emitFlags(e *emitter, isSub bool) {
	e.local(0x20, rLocal)
	e.i64c(63)
	e.byte(0x88)
	e.i64c(31)
	e.byte(0x86)
	e.local(0x20, rLocal)
	e.bytes(0x50, 0xad)
	e.i64c(30)
	e.bytes(0x86, 0x84)
	if isSub {
		e.local(0x20, aLocal)
		e.local(0x20, bLocal)
		e.byte(0x5a)
	} else {
		e.local(0x20, rLocal)
		e.local(0x20, aLocal)
		e.byte(0x54)
	}
	e.byte(0xad)
	e.i64c(29)
	e.bytes(0x86, 0x84)
	e.local(0x20, aLocal)
	e.local(0x20, bLocal)
	e.byte(0x85)
	if !isSub {
		e.i64c(^uint64(0))
		e.byte(0x85)
	}
	e.local(0x20, aLocal)
	e.local(0x20, rLocal)
	e.bytes(0x85, 0x83)
	e.i64c(63)
	e.byte(0x88)
	e.i64c(28)
	e.bytes(0x86, 0x84)
	e.local(0x21, nzcvLocal)
}

// guest RAM in a SharedArrayBuffer: what an SMP Go engine would have to do per access
//
//go:wasmexport sab_bench
func sabBench(n int32) (sum int32) {
	view := js.Global().Get("sharedView")
	for k := range n {
		sum += int32(view.Call("getUint32", (k*4)&0xfffc, true).Int())
	}
	return
}

func main() {
	ramBase = uintptr(unsafe.Pointer(&arena[ramOffset]))
	js.Global().Call("goReady")
	// keep the runtime alive for the wasmexport calls
	select {}
}
