#+vet explicit-allocators
package lexer

import "base:intrinsics"

// Collision-free multiply-and-shift perfect-hash seed over all 87 JS/TS keywords (lengths 2..=11).
KEYWORD_HASH_SEED :: u64(17_825_894_737_173_976_417)

// 16-byte entry packing the complete keyword spelling (prefix[0..8], suffix[0..3], len in top byte).
Keyword_Entry :: struct {
	prefix:         u64,
	suffix_and_len: u32,
	kind:           Token_Kind,
	_pad:           [3]u8,
}

#assert(size_of(Keyword_Entry) == 16 && align_of(Keyword_Entry) == 8)

// Compute the 9-bit table slot index in [0, 512).
@(require_results)
keyword_hash_slot :: #force_inline proc "contextless" (prefix: u64, suffix_and_len: u32) -> u32 {
	return u32(((prefix ~ (u64(suffix_and_len) << 21)) * KEYWORD_HASH_SEED) >> 55)
}

// 512-slot (8 KiB) collision-free static perfect-hash table for all 87 keywords.
// Empty slots have suffix_and_len == 0, which never matches any length 2..=11 lookup.
@(rodata, align = 64)
KEYWORD_TABLE := [512]Keyword_Entry{
	1   = {prefix = 0x00006E7275746572, suffix_and_len = 0x06000000, kind = .Return},
	5   = {prefix = 0x000000726576656E, suffix_and_len = 0x05000000, kind = .Never},
	12  = {prefix = 0x65636E6174736E69, suffix_and_len = 0x0A00666F, kind = .Instanceof},
	15  = {prefix = 0x0000657571696E75, suffix_and_len = 0x06000000, kind = .Unique},
	27  = {prefix = 0x0000007469617761, suffix_and_len = 0x05000000, kind = .Await},
	29  = {prefix = 0x0000000065707974, suffix_and_len = 0x04000000, kind = .Type},
	37  = {prefix = 0x656E696665646E75, suffix_and_len = 0x09000064, kind = .Undefined},
	39  = {prefix = 0x000000000000666F, suffix_and_len = 0x02000000, kind = .Of},
	42  = {prefix = 0x000000006D6F7266, suffix_and_len = 0x04000000, kind = .From},
	47  = {prefix = 0x0000000000746567, suffix_and_len = 0x03000000, kind = .Get},
	59  = {prefix = 0x796C6E6F64616572, suffix_and_len = 0x08000000, kind = .Readonly},
	64  = {prefix = 0x0000747265737361, suffix_and_len = 0x06000000, kind = .Assert},
	75  = {prefix = 0x0000000000797274, suffix_and_len = 0x03000000, kind = .Try},
	82  = {prefix = 0x0000666F65707974, suffix_and_len = 0x06000000, kind = .Typeof},
	88  = {prefix = 0x6E6F6974636E7566, suffix_and_len = 0x08000000, kind = .Function},
	94  = {prefix = 0x0000007265707573, suffix_and_len = 0x05000000, kind = .Super},
	96  = {prefix = 0x000074726F707865, suffix_and_len = 0x06000000, kind = .Export},
	99  = {prefix = 0x0000656C75646F6D, suffix_and_len = 0x06000000, kind = .Module},
	102 = {prefix = 0x0000746567726174, suffix_and_len = 0x06000000, kind = .Target},
	118 = {prefix = 0x0000000064696F76, suffix_and_len = 0x04000000, kind = .Void},
	119 = {prefix = 0x6361667265746E69, suffix_and_len = 0x09000065, kind = .Interface},
	122 = {prefix = 0x63757274736E6F63, suffix_and_len = 0x0B726F74, kind = .Constructor},
	126 = {prefix = 0x000000006C6C756E, suffix_and_len = 0x04000000, kind = .Null},
	128 = {prefix = 0x0000000000796E61, suffix_and_len = 0x03000000, kind = .Any},
	138 = {prefix = 0x0000000000007369, suffix_and_len = 0x02000000, kind = .Is},
	142 = {prefix = 0x0000000000006669, suffix_and_len = 0x02000000, kind = .If},
	160 = {prefix = 0x0000000065736163, suffix_and_len = 0x04000000, kind = .Case},
	174 = {prefix = 0x00006C61626F6C67, suffix_and_len = 0x06000000, kind = .Global},
	179 = {prefix = 0x0000000000006E69, suffix_and_len = 0x02000000, kind = .In},
	187 = {prefix = 0x0000000000726F66, suffix_and_len = 0x03000000, kind = .For},
	190 = {prefix = 0x00796C6C616E6966, suffix_and_len = 0x07000000, kind = .Finally},
	193 = {prefix = 0x0000656372756F73, suffix_and_len = 0x06000000, kind = .Source},
	194 = {prefix = 0x0073646E65747865, suffix_and_len = 0x07000000, kind = .Extends},
	195 = {prefix = 0x000000006D756E65, suffix_and_len = 0x04000000, kind = .Enum},
	197 = {prefix = 0x006567616B636170, suffix_and_len = 0x07000000, kind = .Package},
	199 = {prefix = 0x69736E6972746E69, suffix_and_len = 0x09000063, kind = .Intrinsic},
	205 = {prefix = 0x00006C6F626D7973, suffix_and_len = 0x06000000, kind = .Symbol},
	222 = {prefix = 0x656469727265766F, suffix_and_len = 0x08000000, kind = .Override},
	227 = {prefix = 0x6569667369746173, suffix_and_len = 0x09000073, kind = .Satisfies},
	231 = {prefix = 0x0000000000726176, suffix_and_len = 0x03000000, kind = .Var},
	238 = {prefix = 0x0000000068746977, suffix_and_len = 0x04000000, kind = .With},
	241 = {prefix = 0x0000000065736C65, suffix_and_len = 0x04000000, kind = .Else},
	242 = {prefix = 0x0000746E69676962, suffix_and_len = 0x06000000, kind = .Bigint},
	246 = {prefix = 0x00000065736C6166, suffix_and_len = 0x05000000, kind = .False},
	252 = {prefix = 0x0065726975716572, suffix_and_len = 0x07000000, kind = .Require},
	254 = {prefix = 0x0000006B61657262, suffix_and_len = 0x05000000, kind = .Break},
	257 = {prefix = 0x006572616C636564, suffix_and_len = 0x07000000, kind = .Declare},
	265 = {prefix = 0x726F737365636361, suffix_and_len = 0x08000000, kind = .Accessor},
	276 = {prefix = 0x0000000000007361, suffix_and_len = 0x02000000, kind = .As},
	277 = {prefix = 0x000000006174656D, suffix_and_len = 0x04000000, kind = .Meta},
	278 = {prefix = 0x0000676E69727473, suffix_and_len = 0x06000000, kind = .String},
	279 = {prefix = 0x0000007265666564, suffix_and_len = 0x05000000, kind = .Defer},
	280 = {prefix = 0x006E776F6E6B6E75, suffix_and_len = 0x07000000, kind = .Unknown},
	296 = {prefix = 0x0000007373616C63, suffix_and_len = 0x05000000, kind = .Class},
	300 = {prefix = 0x0000636974617473, suffix_and_len = 0x06000000, kind = .Static},
	302 = {prefix = 0x0065746176697270, suffix_and_len = 0x07000000, kind = .Private},
	319 = {prefix = 0x000000676E697375, suffix_and_len = 0x05000000, kind = .Using},
	332 = {prefix = 0x000000636E797361, suffix_and_len = 0x05000000, kind = .Async},
	341 = {prefix = 0x7265676775626564, suffix_and_len = 0x08000000, kind = .Debugger},
	352 = {prefix = 0x0000000000746573, suffix_and_len = 0x03000000, kind = .Set},
	372 = {prefix = 0x000000646C656979, suffix_and_len = 0x05000000, kind = .Yield},
	384 = {prefix = 0x000000776F726874, suffix_and_len = 0x05000000, kind = .Throw},
	387 = {prefix = 0x000000000077656E, suffix_and_len = 0x03000000, kind = .New},
	392 = {prefix = 0x0000686374697773, suffix_and_len = 0x06000000, kind = .Switch},
	398 = {prefix = 0x65756E69746E6F63, suffix_and_len = 0x08000000, kind = .Continue},
	405 = {prefix = 0x006E61656C6F6F62, suffix_and_len = 0x07000000, kind = .Boolean},
	424 = {prefix = 0x000063696C627570, suffix_and_len = 0x06000000, kind = .Public},
	425 = {prefix = 0x000074726F706D69, suffix_and_len = 0x06000000, kind = .Import},
	426 = {prefix = 0x0000007265666E69, suffix_and_len = 0x05000000, kind = .Infer},
	430 = {prefix = 0x000000666F79656B, suffix_and_len = 0x05000000, kind = .Keyof},
	433 = {prefix = 0x00746C7561666564, suffix_and_len = 0x07000000, kind = .Default},
	445 = {prefix = 0x0000000065757274, suffix_and_len = 0x04000000, kind = .True},
	446 = {prefix = 0x00006574656C6564, suffix_and_len = 0x06000000, kind = .Delete},
	449 = {prefix = 0x0000000073696874, suffix_and_len = 0x04000000, kind = .This},
	462 = {prefix = 0x0000000000006F64, suffix_and_len = 0x02000000, kind = .Do},
	463 = {prefix = 0x0073747265737361, suffix_and_len = 0x07000000, kind = .Asserts},
	468 = {prefix = 0x7463617274736261, suffix_and_len = 0x08000000, kind = .Abstract},
	472 = {prefix = 0x65746365746F7270, suffix_and_len = 0x09000064, kind = .Protected},
	473 = {prefix = 0x000000000074656C, suffix_and_len = 0x03000000, kind = .Let},
	479 = {prefix = 0x63617073656D616E, suffix_and_len = 0x09000065, kind = .Namespace},
	495 = {prefix = 0x000000000074756F, suffix_and_len = 0x03000000, kind = .Out},
	497 = {prefix = 0x00007265626D756E, suffix_and_len = 0x06000000, kind = .Number},
	498 = {prefix = 0x000000656C696877, suffix_and_len = 0x05000000, kind = .While},
	501 = {prefix = 0x6E656D656C706D69, suffix_and_len = 0x0A007374, kind = .Implements},
	504 = {prefix = 0x0000006863746163, suffix_and_len = 0x05000000, kind = .Catch},
	507 = {prefix = 0x00007463656A626F, suffix_and_len = 0x06000000, kind = .Object},
	508 = {prefix = 0x00000074736E6F63, suffix_and_len = 0x05000000, kind = .Const},
}

// Zero-table first-byte + length-switched keyword matcher for pre-checked lengths `2 <= n <= 11`.
// Eliminates the 8 KiB KEYWORD_TABLE L1d footprint and 64-bit multiply while using 8/16/32/64-bit
// unaligned loads tailored to each length after dispatching on `ptr[0]`.
@(private, require_results)
_match_keyword_len_checked :: #force_inline proc "contextless" (ptr: [^]u8, n: uint) -> Token_Kind #no_bounds_check {
	when ODIN_ENDIAN == .Little {
		switch ptr[0] {
		case 'a':
			switch n {
			case 2: if ptr[1] == 's' { return .As } // as
			case 3: if intrinsics.unaligned_load((^u16)(ptr[1:])) == 0x796E { return .Any } // any
			case 5:
				switch intrinsics.unaligned_load((^u32)(ptr[1:])) {
				case 0x636E7973: return .Async // async
				case 0x74696177: return .Await // await
				}
			case 6: if intrinsics.unaligned_load((^u32)(ptr[1:])) == 0x72657373 && ptr[5] == 't' { return .Assert } // assert
			case 7: if intrinsics.unaligned_load((^u32)(ptr[1:])) == 0x72657373 && intrinsics.unaligned_load((^u16)(ptr[5:])) == 0x7374 { return .Asserts } // asserts
			case 8:
				switch intrinsics.unaligned_load((^u64)(ptr)) {
				case 0x7463617274736261: return .Abstract // abstract
				case 0x726F737365636361: return .Accessor // accessor
				}
			}
		case 'b':
			switch n {
			case 5: if intrinsics.unaligned_load((^u32)(ptr[1:])) == 0x6B616572 { return .Break } // break
			case 6: if intrinsics.unaligned_load((^u32)(ptr[1:])) == 0x6E696769 && ptr[5] == 't' { return .Bigint } // bigint
			case 7: if intrinsics.unaligned_load((^u32)(ptr[1:])) == 0x656C6F6F && intrinsics.unaligned_load((^u16)(ptr[5:])) == 0x6E61 { return .Boolean } // boolean
			}
		case 'c':
			switch n {
			case 4: if intrinsics.unaligned_load((^u32)(ptr)) == 0x65736163 { return .Case } // case
			case 5:
				switch intrinsics.unaligned_load((^u32)(ptr[1:])) {
				case 0x68637461: return .Catch // catch
				case 0x7373616C: return .Class // class
				case 0x74736E6F: return .Const // const
				}
			case 8: if intrinsics.unaligned_load((^u64)(ptr)) == 0x65756E69746E6F63 { return .Continue } // continue
			case 11: if intrinsics.unaligned_load((^u64)(ptr[1:])) == 0x7463757274736E6F && intrinsics.unaligned_load((^u16)(ptr[9:])) == 0x726F { return .Constructor } // constructor
			}
		case 'd':
			switch n {
			case 2: if ptr[1] == 'o' { return .Do } // do
			case 5: if intrinsics.unaligned_load((^u32)(ptr[1:])) == 0x72656665 { return .Defer } // defer
			case 6: if intrinsics.unaligned_load((^u32)(ptr[1:])) == 0x74656C65 && ptr[5] == 'e' { return .Delete } // delete
			case 7:
				switch intrinsics.unaligned_load((^u32)(ptr[1:])) {
				case 0x616C6365: if intrinsics.unaligned_load((^u16)(ptr[5:])) == 0x6572 { return .Declare } // declare
				case 0x75616665: if intrinsics.unaligned_load((^u16)(ptr[5:])) == 0x746C { return .Default } // default
				}
			case 8: if intrinsics.unaligned_load((^u64)(ptr)) == 0x7265676775626564 { return .Debugger } // debugger
			}
		case 'e':
			switch n {
			case 4:
				switch intrinsics.unaligned_load((^u32)(ptr)) {
				case 0x65736C65: return .Else // else
				case 0x6D756E65: return .Enum // enum
				}
			case 6: if intrinsics.unaligned_load((^u32)(ptr[1:])) == 0x726F7078 && ptr[5] == 't' { return .Export } // export
			case 7: if intrinsics.unaligned_load((^u32)(ptr[1:])) == 0x6E657478 && intrinsics.unaligned_load((^u16)(ptr[5:])) == 0x7364 { return .Extends } // extends
			}
		case 'f':
			switch n {
			case 3: if intrinsics.unaligned_load((^u16)(ptr[1:])) == 0x726F { return .For } // for
			case 4: if intrinsics.unaligned_load((^u32)(ptr)) == 0x6D6F7266 { return .From } // from
			case 5: if intrinsics.unaligned_load((^u32)(ptr[1:])) == 0x65736C61 { return .False } // false
			case 7: if intrinsics.unaligned_load((^u32)(ptr[1:])) == 0x6C616E69 && intrinsics.unaligned_load((^u16)(ptr[5:])) == 0x796C { return .Finally } // finally
			case 8: if intrinsics.unaligned_load((^u64)(ptr)) == 0x6E6F6974636E7566 { return .Function } // function
			}
		case 'g':
			switch n {
			case 3: if intrinsics.unaligned_load((^u16)(ptr[1:])) == 0x7465 { return .Get } // get
			case 6: if intrinsics.unaligned_load((^u32)(ptr[1:])) == 0x61626F6C && ptr[5] == 'l' { return .Global } // global
			}
		case 'i':
			switch n {
			case 2:
				switch ptr[1] {
				case 'f': return .If // if
				case 'n': return .In // in
				case 's': return .Is // is
				}
			case 5: if intrinsics.unaligned_load((^u32)(ptr[1:])) == 0x7265666E { return .Infer } // infer
			case 6: if intrinsics.unaligned_load((^u32)(ptr[1:])) == 0x726F706D && ptr[5] == 't' { return .Import } // import
			case 9:
				switch intrinsics.unaligned_load((^u64)(ptr[1:])) {
				case 0x656361667265746E: return .Interface // interface
				case 0x6369736E6972746E: return .Intrinsic // intrinsic
				}
			case 10:
				switch intrinsics.unaligned_load((^u64)(ptr[1:])) {
				case 0x746E656D656C706D: if ptr[9] == 's' { return .Implements } // implements
				case 0x6F65636E6174736E: if ptr[9] == 'f' { return .Instanceof } // instanceof
				}
			}
		case 'k':
			if n == 5 && intrinsics.unaligned_load((^u32)(ptr[1:])) == 0x666F7965 { return .Keyof } // keyof
		case 'l':
			if n == 3 && intrinsics.unaligned_load((^u16)(ptr[1:])) == 0x7465 { return .Let } // let
		case 'm':
			switch n {
			case 4: if intrinsics.unaligned_load((^u32)(ptr)) == 0x6174656D { return .Meta } // meta
			case 6: if intrinsics.unaligned_load((^u32)(ptr[1:])) == 0x6C75646F && ptr[5] == 'e' { return .Module } // module
			}
		case 'n':
			switch n {
			case 3: if intrinsics.unaligned_load((^u16)(ptr[1:])) == 0x7765 { return .New } // new
			case 4: if intrinsics.unaligned_load((^u32)(ptr)) == 0x6C6C756E { return .Null } // null
			case 5: if intrinsics.unaligned_load((^u32)(ptr[1:])) == 0x72657665 { return .Never } // never
			case 6: if intrinsics.unaligned_load((^u32)(ptr[1:])) == 0x65626D75 && ptr[5] == 'r' { return .Number } // number
			case 9: if intrinsics.unaligned_load((^u64)(ptr[1:])) == 0x6563617073656D61 { return .Namespace } // namespace
			}
		case 'o':
			switch n {
			case 2: if ptr[1] == 'f' { return .Of } // of
			case 3: if intrinsics.unaligned_load((^u16)(ptr[1:])) == 0x7475 { return .Out } // out
			case 6: if intrinsics.unaligned_load((^u32)(ptr[1:])) == 0x63656A62 && ptr[5] == 't' { return .Object } // object
			case 8: if intrinsics.unaligned_load((^u64)(ptr)) == 0x656469727265766F { return .Override } // override
			}
		case 'p':
			switch n {
			case 6: if intrinsics.unaligned_load((^u32)(ptr[1:])) == 0x696C6275 && ptr[5] == 'c' { return .Public } // public
			case 7:
				switch intrinsics.unaligned_load((^u32)(ptr[1:])) {
				case 0x616B6361: if intrinsics.unaligned_load((^u16)(ptr[5:])) == 0x6567 { return .Package } // package
				case 0x61766972: if intrinsics.unaligned_load((^u16)(ptr[5:])) == 0x6574 { return .Private } // private
				}
			case 9: if intrinsics.unaligned_load((^u64)(ptr[1:])) == 0x6465746365746F72 { return .Protected } // protected
			}
		case 'r':
			switch n {
			case 6: if intrinsics.unaligned_load((^u32)(ptr[1:])) == 0x72757465 && ptr[5] == 'n' { return .Return } // return
			case 7: if intrinsics.unaligned_load((^u32)(ptr[1:])) == 0x69757165 && intrinsics.unaligned_load((^u16)(ptr[5:])) == 0x6572 { return .Require } // require
			case 8: if intrinsics.unaligned_load((^u64)(ptr)) == 0x796C6E6F64616572 { return .Readonly } // readonly
			}
		case 's':
			switch n {
			case 3: if intrinsics.unaligned_load((^u16)(ptr[1:])) == 0x7465 { return .Set } // set
			case 5: if intrinsics.unaligned_load((^u32)(ptr[1:])) == 0x72657075 { return .Super } // super
			case 6:
				switch intrinsics.unaligned_load((^u32)(ptr[1:])) {
				case 0x6372756F: if ptr[5] == 'e' { return .Source } // source
				case 0x69746174: if ptr[5] == 'c' { return .Static } // static
				case 0x6E697274: if ptr[5] == 'g' { return .String } // string
				case 0x63746977: if ptr[5] == 'h' { return .Switch } // switch
				case 0x6F626D79: if ptr[5] == 'l' { return .Symbol } // symbol
				}
			case 9: if intrinsics.unaligned_load((^u64)(ptr[1:])) == 0x7365696673697461 { return .Satisfies } // satisfies
			}
		case 't':
			switch n {
			case 3: if intrinsics.unaligned_load((^u16)(ptr[1:])) == 0x7972 { return .Try } // try
			case 4:
				switch intrinsics.unaligned_load((^u32)(ptr)) {
				case 0x73696874: return .This // this
				case 0x65757274: return .True // true
				case 0x65707974: return .Type // type
				}
			case 5: if intrinsics.unaligned_load((^u32)(ptr[1:])) == 0x776F7268 { return .Throw } // throw
			case 6:
				switch intrinsics.unaligned_load((^u32)(ptr[1:])) {
				case 0x65677261: if ptr[5] == 't' { return .Target } // target
				case 0x6F657079: if ptr[5] == 'f' { return .Typeof } // typeof
				}
			}
		case 'u':
			switch n {
			case 5: if intrinsics.unaligned_load((^u32)(ptr[1:])) == 0x676E6973 { return .Using } // using
			case 6: if intrinsics.unaligned_load((^u32)(ptr[1:])) == 0x7571696E && ptr[5] == 'e' { return .Unique } // unique
			case 7: if intrinsics.unaligned_load((^u32)(ptr[1:])) == 0x6F6E6B6E && intrinsics.unaligned_load((^u16)(ptr[5:])) == 0x6E77 { return .Unknown } // unknown
			case 9: if intrinsics.unaligned_load((^u64)(ptr[1:])) == 0x64656E696665646E { return .Undefined } // undefined
			}
		case 'v':
			switch n {
			case 3: if intrinsics.unaligned_load((^u16)(ptr[1:])) == 0x7261 { return .Var } // var
			case 4: if intrinsics.unaligned_load((^u32)(ptr)) == 0x64696F76 { return .Void } // void
			}
		case 'w':
			switch n {
			case 4: if intrinsics.unaligned_load((^u32)(ptr)) == 0x68746977 { return .With } // with
			case 5: if intrinsics.unaligned_load((^u32)(ptr[1:])) == 0x656C6968 { return .While } // while
			}
		case 'y':
			if n == 5 && intrinsics.unaligned_load((^u32)(ptr[1:])) == 0x646C6569 { return .Yield } // yield
		}
		return .Ident
	} else {
		prefix: u64
		suffix: u32
		for i in 0 ..< n {
			if i < 8 {
				prefix |= u64(ptr[i]) << (i * 8)
			} else {
				suffix |= u32(ptr[i]) << ((i - 8) * 8)
			}
		}
		suffix_and_len := suffix | (u32(n) << 24)
		slot := keyword_hash_slot(prefix, suffix_and_len)
		entry := KEYWORD_TABLE[slot]
		if entry.prefix == prefix && entry.suffix_and_len == suffix_and_len {
			return entry.kind
		}
		return .Ident
	}
}

// Classify an identifier byte slice as a keyword Token_Kind or .Ident via zero-table first-byte +
// length-switched integer comparisons (zero 8 KiB L1d table pollution, zero 64-bit multiply).
@(require_results)
match_keyword :: #force_inline proc "contextless" (bytes: []u8) -> Token_Kind #no_bounds_check {
	n := uint(len(bytes))
	if n < 2 || n > 11 {
		return .Ident
	}
	return _match_keyword_len_checked(raw_data(bytes), n)
}

// Return the canonical source spelling of a keyword Token_Kind, or "" for non-keywords.
@(require_results)
keyword_to_str :: proc "contextless" (kind: Token_Kind) -> string {
	#partial switch kind {
	case .Await:       return "await"
	case .Break:       return "break"
	case .Case:        return "case"
	case .Catch:       return "catch"
	case .Class:       return "class"
	case .Const:       return "const"
	case .Continue:    return "continue"
	case .Debugger:    return "debugger"
	case .Default:     return "default"
	case .Delete:      return "delete"
	case .Do:          return "do"
	case .Else:        return "else"
	case .Enum:        return "enum"
	case .Export:      return "export"
	case .Extends:     return "extends"
	case .Finally:     return "finally"
	case .For:         return "for"
	case .Function:    return "function"
	case .If:          return "if"
	case .Import:      return "import"
	case .In:          return "in"
	case .Instanceof:  return "instanceof"
	case .New:         return "new"
	case .Return:      return "return"
	case .Super:       return "super"
	case .Switch:      return "switch"
	case .This:        return "this"
	case .Throw:       return "throw"
	case .Try:         return "try"
	case .Typeof:      return "typeof"
	case .Var:         return "var"
	case .Void:        return "void"
	case .While:       return "while"
	case .With:        return "with"
	case .Yield:       return "yield"
	case .True:        return "true"
	case .False:       return "false"
	case .Null:        return "null"
	case .Let:         return "let"
	case .Implements:  return "implements"
	case .Interface:   return "interface"
	case .Package:     return "package"
	case .Private:     return "private"
	case .Protected:   return "protected"
	case .Public:      return "public"
	case .Static:      return "static"
	case .Accessor:    return "accessor"
	case .Async:       return "async"
	case .Defer:       return "defer"
	case .From:        return "from"
	case .Get:         return "get"
	case .Meta:        return "meta"
	case .Of:          return "of"
	case .Set:         return "set"
	case .Source:      return "source"
	case .Target:      return "target"
	case .Abstract:    return "abstract"
	case .Any:         return "any"
	case .As:          return "as"
	case .Assert:      return "assert"
	case .Asserts:     return "asserts"
	case .Bigint:      return "bigint"
	case .Boolean:     return "boolean"
	case .Constructor: return "constructor"
	case .Declare:     return "declare"
	case .Global:      return "global"
	case .Infer:       return "infer"
	case .Intrinsic:   return "intrinsic"
	case .Is:          return "is"
	case .Keyof:       return "keyof"
	case .Module:      return "module"
	case .Namespace:   return "namespace"
	case .Never:       return "never"
	case .Number:      return "number"
	case .Object:      return "object"
	case .Out:         return "out"
	case .Override:    return "override"
	case .Readonly:    return "readonly"
	case .Require:     return "require"
	case .Satisfies:   return "satisfies"
	case .String:      return "string"
	case .Symbol:      return "symbol"
	case .Type:        return "type"
	case .Undefined:   return "undefined"
	case .Unique:      return "unique"
	case .Unknown:     return "unknown"
	case .Using:       return "using"
	}
	return ""
}
