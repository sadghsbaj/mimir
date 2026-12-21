#+vet explicit-allocators
package css_props

// =============================================================================
// CSS Shorthand DAG & Exact Cascade-Overlap Engine
// =============================================================================

// Directed edge from a CSS shorthand property index to one of its direct longhands.
Shorthand_Edge :: struct {
	shorthand: u16,
	longhand:  u16,
}

#assert(size_of(Shorthand_Edge) == 4)

@(private = "file")
_Shorthand_Range :: struct {
	start: u16,
	count: u8,
}

#assert(size_of(_Shorthand_Range) == 4)

@(private = "file")
_Leaf_Cascade_Meta :: struct {
	lp_family:   u8, // 0 = none, 1..22 = logical/physical axis family
	lp_axis:     u8, // 0 = none, 1 = logical, 2 = physical
	alias_group: u8, // 0 = none, 1..17 = legacy/spec alias equivalence class
}

#assert(size_of(_Leaf_Cascade_Meta) == 3)

// Return true iff `idx` is a CSS shorthand property (including `all`).
@(require_results)
is_shorthand_property :: proc "contextless" (idx: u16) -> bool {
	if int(idx) >= CSS_PROP_COUNT {
		return false
	}
	if idx == CSS_PROP_ALL_INDEX {
		return true
	}
	#no_bounds_check return _SHORTHAND_INDEX[idx].count > 0
}

// Return true iff `shorthand_idx` transitively sets or resets `longhand_idx`.
// Per CSS Cascading 4, `all` matches every property except `direction` and `unicode-bidi`.
@(require_results)
is_shorthand_of :: proc "contextless" (shorthand_idx: u16, longhand_idx: u16) -> bool {
	if int(shorthand_idx) >= CSS_PROP_COUNT || int(longhand_idx) >= CSS_PROP_COUNT || shorthand_idx == longhand_idx {
		return false
	}
	if shorthand_idx == CSS_PROP_ALL_INDEX {
		return longhand_idx != CSS_PROP_DIRECTION_INDEX && longhand_idx != CSS_PROP_UNICODE_BIDI_INDEX
	}
	#no_bounds_check root := _SHORTHAND_INDEX[shorthand_idx]
	if root.count == 0 {
		return false
	}

	// Fast 1-hop check covers the common direct shorthand -> longhand query.
	root_end := int(root.start) + int(root.count)
	for i := int(root.start); i < root_end; i += 1 {
		#no_bounds_check if SHORTHAND_EDGES[i].longhand == longhand_idx {
			return true
		}
	}

	// Bounded stack BFS over transitive shorthand edges (max reachable nodes <= 52).
	queue: [64]u16 = ---
	visited: [13]u64
	q_head := 0
	q_tail := 0
	for i := int(root.start); i < root_end; i += 1 {
		#no_bounds_check child := SHORTHAND_EDGES[i].longhand
		#no_bounds_check if _SHORTHAND_INDEX[child].count > 0 {
			word := child >> 6
			mask := u64(1) << (child & 63)
			#no_bounds_check if (visited[word] & mask) == 0 {
				#no_bounds_check visited[word] |= mask
				#no_bounds_check queue[q_tail] = child
				q_tail += 1
			}
		}
	}
	for q_head < q_tail {
		#no_bounds_check cur := queue[q_head]
		q_head += 1
		#no_bounds_check r := _SHORTHAND_INDEX[cur]
		r_end := int(r.start) + int(r.count)
		for i := int(r.start); i < r_end; i += 1 {
			#no_bounds_check next := SHORTHAND_EDGES[i].longhand
			if next == longhand_idx {
				return true
			}
			#no_bounds_check if _SHORTHAND_INDEX[next].count > 0 && q_tail < len(queue) {
				word := next >> 6
				mask := u64(1) << (next & 63)
				#no_bounds_check if (visited[word] & mask) == 0 {
					#no_bounds_check visited[word] |= mask
					#no_bounds_check queue[q_tail] = next
					q_tail += 1
				}
			}
		}
	}
	return false
}

// Return true iff reordering `a_idx` and `b_idx` can alter CSS cascade semantics.
// Detects identical properties, shorthand/longhand pairs (including `all`), partial
// cross-shorthand overlaps (e.g. `border-width` vs `border-top`, `white-space` vs
// `text-wrap`), legacy/spec aliases (e.g. `word-wrap` vs `overflow-wrap`), and
// logical-vs-physical axis overlaps (e.g. `margin-block` vs `margin-top`).
@(require_results)
props_overlap_cascade :: proc "contextless" (a_idx: u16, b_idx: u16) -> bool {
	if int(a_idx) >= CSS_PROP_COUNT || int(b_idx) >= CSS_PROP_COUNT {
		return false
	}
	if a_idx == b_idx {
		return true
	}
	if a_idx == CSS_PROP_ALL_INDEX {
		return b_idx != CSS_PROP_DIRECTION_INDEX && b_idx != CSS_PROP_UNICODE_BIDI_INDEX
	}
	if b_idx == CSS_PROP_ALL_INDEX {
		return a_idx != CSS_PROP_DIRECTION_INDEX && a_idx != CSS_PROP_UNICODE_BIDI_INDEX
	}

	// Fast leaf-to-leaf path (no BFS, ~2 ns).
	#no_bounds_check a_sh := _SHORTHAND_INDEX[a_idx].count > 0
	#no_bounds_check b_sh := _SHORTHAND_INDEX[b_idx].count > 0
	if !a_sh && !b_sh {
		return _leaves_overlap(a_idx, b_idx)
	}

	// Expand each property to its transitive leaf longhands (max 29 leaves for `border`).
	a_leaves: [48]u16 = ---
	b_leaves: [48]u16 = ---
	na := _collect_leaves(a_idx, a_leaves[:])
	nb := _collect_leaves(b_idx, b_leaves[:])
	for i in 0 ..< na {
		#no_bounds_check la := a_leaves[i]
		for j in 0 ..< nb {
			#no_bounds_check lb := b_leaves[j]
			if _leaves_overlap(la, lb) {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_leaves_overlap :: #force_inline proc "contextless" (a_idx: u16, b_idx: u16) -> bool {
	if a_idx == b_idx {
		return true
	}
	#no_bounds_check ma := _LEAF_CASCADE_META[a_idx]
	#no_bounds_check mb := _LEAF_CASCADE_META[b_idx]
	if ma.alias_group != 0 && ma.alias_group == mb.alias_group {
		return true
	}
	if ma.lp_family != 0 && ma.lp_family == mb.lp_family && ma.lp_axis != mb.lp_axis {
		return true
	}
	return false
}

@(private = "file", require_results)
_collect_leaves :: proc "contextless" (root_idx: u16, out: []u16) -> int {
	#no_bounds_check if _SHORTHAND_INDEX[root_idx].count == 0 {
		#no_bounds_check out[0] = root_idx
		return 1
	}
	queue: [64]u16 = ---
	visited: [13]u64
	queue[0] = root_idx
	#no_bounds_check visited[root_idx >> 6] = u64(1) << (root_idx & 63)
	q_head := 0
	q_tail := 1
	n_leaves := 0
	for q_head < q_tail {
		#no_bounds_check cur := queue[q_head]
		q_head += 1
		#no_bounds_check r := _SHORTHAND_INDEX[cur]
		r_end := int(r.start) + int(r.count)
		for i := int(r.start); i < r_end; i += 1 {
			#no_bounds_check next := SHORTHAND_EDGES[i].longhand
			word := next >> 6
			mask := u64(1) << (next & 63)
			#no_bounds_check if (visited[word] & mask) != 0 {
				continue
			}
			#no_bounds_check visited[word] |= mask
			#no_bounds_check if _SHORTHAND_INDEX[next].count == 0 {
				if n_leaves < len(out) {
					#no_bounds_check out[n_leaves] = next
					n_leaves += 1
				}
			} else if q_tail < len(queue) {
				#no_bounds_check queue[q_tail] = next
				q_tail += 1
			}
		}
	}
	return n_leaves
}

// Complete directed shorthand -> longhand edges (171 shorthands + `all`, 572 edges).
// Grouped ascending by shorthand index (and ascending longhand index within each shorthand).
@(rodata)
SHORTHAND_EDGES := [572]Shorthand_Edge{
	{9, 11}, {9, 12}, {9, 13}, {9, 14}, {9, 15}, {9, 16},
	{9, 17}, {9, 18}, {9, 21}, {9, 22}, {9, 23}, {18, 19},
	{18, 20}, {29, 30}, {29, 32}, {29, 33}, {29, 34}, {29, 35},
	{29, 36}, {29, 41}, {29, 46}, {36, 37}, {36, 38}, {36, 39},
	{36, 40}, {41, 42}, {41, 43}, {41, 44}, {41, 45}, {51, 52},
	{51, 53}, {51, 54}, {51, 55}, {59, 60}, {59, 77}, {59, 88},
	{59, 91}, {59, 97}, {59, 114}, {59, 122}, {59, 132}, {59, 133},
	{59, 141}, {60, 62}, {60, 63}, {60, 69}, {60, 75}, {60, 76},
	{61, 64}, {61, 70}, {62, 65}, {62, 71}, {63, 65}, {63, 67},
	{63, 68}, {66, 89}, {66, 90}, {69, 71}, {69, 73}, {69, 74},
	{72, 130}, {72, 131}, {75, 67}, {75, 73}, {76, 68}, {76, 74},
	{77, 79}, {77, 83}, {77, 84}, {81, 80}, {81, 82}, {86, 61},
	{86, 78}, {86, 98}, {86, 115}, {86, 123}, {86, 134}, {88, 79},
	{88, 116}, {88, 124}, {88, 135}, {91, 92}, {91, 93}, {91, 94},
	{91, 95}, {91, 96}, {97, 99}, {97, 100}, {97, 106}, {97, 112},
	{97, 113}, {98, 101}, {98, 107}, {99, 102}, {99, 108}, {100, 102},
	{100, 104}, {100, 105}, {103, 89}, {103, 130}, {106, 108}, {106, 110},
	{106, 111}, {109, 90}, {109, 131}, {112, 104}, {112, 110}, {113, 105},
	{113, 111}, {114, 116}, {114, 118}, {114, 119}, {117, 80}, {117, 136},
	{121, 66}, {121, 72}, {121, 81}, {121, 103}, {121, 109}, {121, 117},
	{121, 125}, {121, 137}, {122, 124}, {122, 126}, {122, 127}, {125, 82},
	{125, 138}, {132, 83}, {132, 118}, {132, 126}, {132, 139}, {133, 135},
	{133, 139}, {133, 140}, {137, 136}, {137, 138}, {141, 84}, {141, 119},
	{141, 127}, {141, 140}, {144, 145}, {144, 146}, {144, 147}, {144, 148},
	{144, 149}, {157, 158}, {157, 159}, {157, 160}, {177, 179}, {177, 190},
	{177, 192}, {180, 181}, {180, 182}, {183, 180}, {183, 184}, {183, 185},
	{183, 186}, {184, 181}, {184, 187}, {185, 182}, {185, 188}, {186, 187},
	{186, 188}, {196, 173}, {196, 176}, {196, 194}, {196, 195}, {202, 199},
	{202, 200}, {202, 201}, {202, 203}, {204, 205}, {204, 206}, {210, 121},
	{210, 211}, {210, 213}, {210, 215}, {210, 225}, {210, 227}, {210, 229},
	{210, 231}, {210, 233}, {210, 238}, {211, 66}, {211, 212}, {211, 221},
	{211, 223}, {212, 222}, {212, 224}, {213, 72}, {213, 214}, {213, 234},
	{213, 236}, {214, 235}, {214, 237}, {215, 81}, {215, 216}, {215, 218},
	{215, 220}, {216, 80}, {216, 217}, {218, 82}, {218, 219}, {220, 217},
	{220, 219}, {221, 89}, {221, 222}, {223, 90}, {223, 224}, {225, 103},
	{225, 221}, {225, 226}, {225, 234}, {226, 222}, {226, 235}, {227, 109},
	{227, 223}, {227, 228}, {227, 236}, {228, 224}, {228, 237}, {229, 117},
	{229, 216}, {229, 230}, {229, 239}, {230, 217}, {230, 240}, {231, 125},
	{231, 218}, {231, 232}, {231, 241}, {232, 219}, {232, 242}, {233, 212},
	{233, 214}, {233, 220}, {233, 226}, {233, 228}, {233, 230}, {233, 232},
	{233, 243}, {234, 130}, {234, 235}, {236, 131}, {236, 237}, {238, 137},
	{238, 239}, {238, 241}, {238, 243}, {239, 136}, {239, 240}, {241, 138},
	{241, 242}, {243, 240}, {243, 242}, {244, 210}, {248, 249}, {248, 250},
	{262, 263}, {262, 264}, {266, 268}, {266, 269}, {266, 271}, {266, 272},
	{266, 273}, {266, 275}, {277, 278}, {277, 281}, {277, 282}, {280, 279},
	{280, 283}, {294, 295}, {294, 296}, {294, 297}, {294, 298}, {294, 299},
	{294, 301}, {294, 302}, {294, 304}, {294, 305}, {294, 311}, {294, 319},
	{294, 320}, {294, 321}, {294, 399}, {306, 307}, {306, 308}, {306, 309},
	{306, 310}, {311, 312}, {311, 313}, {311, 314}, {311, 315}, {311, 316},
	{311, 317}, {311, 318}, {326, 175}, {326, 567}, {329, 331}, {329, 332},
	{329, 333}, {329, 343}, {330, 334}, {330, 339}, {334, 335}, {334, 337},
	{338, 175}, {338, 336}, {338, 341}, {338, 567}, {339, 340}, {339, 342},
	{343, 344}, {343, 345}, {343, 346}, {365, 142}, {365, 367}, {365, 370},
	{365, 392}, {365, 565}, {365, 760}, {367, 368}, {367, 369}, {370, 371},
	{370, 372}, {374, 375}, {374, 376}, {381, 293}, {381, 379}, {381, 380},
	{381, 382}, {381, 383}, {381, 384}, {381, 385}, {381, 386}, {396, 49},
	{396, 209}, {396, 463}, {403, 404}, {403, 405}, {403, 406}, {407, 408},
	{407, 411}, {407, 413}, {407, 416}, {407, 417}, {407, 418}, {408, 409},
	{408, 410}, {413, 414}, {413, 415}, {420, 421}, {420, 424}, {420, 428},
	{429, 430}, {429, 437}, {429, 438}, {429, 439}, {429, 440}, {429, 441},
	{429, 442}, {429, 445}, {429, 446}, {430, 431}, {430, 432}, {430, 433},
	{430, 434}, {430, 435}, {430, 436}, {442, 443}, {442, 444}, {448, 449},
	{448, 450}, {448, 453}, {448, 454}, {448, 455}, {448, 456}, {453, 451},
	{453, 452}, {479, 480}, {479, 481}, {479, 482}, {479, 483}, {479, 484},
	{488, 489}, {488, 491}, {488, 492}, {493, 495}, {493, 507}, {493, 509},
	{493, 510}, {496, 497}, {496, 500}, {496, 501}, {496, 504}, {496, 505},
	{496, 506}, {497, 498}, {497, 499}, {501, 502}, {501, 503}, {512, 513},
	{512, 514}, {512, 515}, {512, 516}, {517, 518}, {517, 521}, {517, 522},
	{517, 525}, {517, 526}, {517, 527}, {518, 519}, {518, 520}, {522, 523},
	{522, 524}, {533, 534}, {533, 535}, {540, 1}, {540, 387}, {541, 2},
	{541, 388}, {542, 3}, {542, 389}, {548, 549}, {548, 550}, {548, 551},
	{561, 562}, {561, 563}, {568, 570}, {568, 581}, {568, 583}, {571, 572},
	{571, 573}, {574, 571}, {574, 575}, {574, 576}, {574, 577}, {575, 572},
	{575, 578}, {576, 573}, {576, 579}, {577, 578}, {577, 579}, {588, 177},
	{588, 568}, {588, 590}, {588, 602}, {588, 604}, {589, 178}, {589, 569},
	{590, 179}, {590, 570}, {591, 180}, {591, 571}, {591, 592}, {591, 593},
	{592, 181}, {592, 572}, {593, 182}, {593, 573}, {594, 183}, {594, 574},
	{594, 591}, {594, 595}, {594, 596}, {594, 597}, {595, 184}, {595, 575},
	{595, 592}, {595, 598}, {596, 185}, {596, 576}, {596, 593}, {596, 599},
	{597, 186}, {597, 577}, {597, 598}, {597, 599}, {598, 187}, {598, 578},
	{599, 188}, {599, 579}, {600, 189}, {600, 580}, {602, 190}, {602, 581},
	{603, 191}, {603, 582}, {604, 192}, {604, 583}, {611, 612}, {611, 615},
	{611, 616}, {611, 619}, {611, 620}, {611, 621}, {612, 613}, {612, 614},
	{616, 617}, {616, 618}, {623, 624}, {623, 627}, {623, 628}, {623, 631},
	{623, 632}, {623, 633}, {624, 625}, {624, 626}, {628, 629}, {628, 630},
	{640, 641}, {640, 642}, {643, 644}, {643, 645}, {643, 651}, {643, 652},
	{646, 647}, {646, 648}, {646, 649}, {646, 650}, {654, 655}, {654, 656},
	{681, 685}, {681, 692}, {681, 697}, {681, 698}, {681, 699}, {681, 700},
	{704, 705}, {704, 706}, {709, 710}, {709, 711}, {709, 726}, {713, 714},
	{713, 716}, {713, 723}, {713, 724}, {717, 718}, {717, 719}, {717, 720},
	{717, 721}, {717, 722}, {727, 728}, {727, 731}, {742, 708}, {742, 743},
	{747, 748}, {747, 749}, {751, 752}, {751, 755}, {751, 758}, {751, 759},
	{752, 753}, {752, 754}, {755, 756}, {755, 757}, {766, 767}, {766, 768},
	{766, 769}, {766, 770}, {766, 771}, {778, 5}, {778, 47}, {778, 48},
	{779, 780}, {779, 781}, {779, 782}, {796, 740}, {796, 741}, {796, 748},
	{796, 797}, {796, 798},
}

@(private = "file", rodata)
_SHORTHAND_INDEX := [CSS_PROP_COUNT]_Shorthand_Range{
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 11}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {11, 2}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {13, 8}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {21, 4}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {25, 4}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {29, 4}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {33, 10}, {43, 5}, {48, 2}, {50, 2}, {52, 3},
	{0, 0}, {0, 0}, {55, 2}, {0, 0}, {0, 0}, {57, 3}, {0, 0}, {0, 0},
	{60, 2}, {0, 0}, {0, 0}, {62, 2}, {64, 2}, {66, 3}, {0, 0}, {0, 0},
	{0, 0}, {69, 2}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {71, 6}, {0, 0},
	{77, 4}, {0, 0}, {0, 0}, {81, 5}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {86, 5}, {91, 2}, {93, 2}, {95, 3}, {0, 0}, {0, 0}, {98, 2},
	{0, 0}, {0, 0}, {100, 3}, {0, 0}, {0, 0}, {103, 2}, {0, 0}, {0, 0},
	{105, 2}, {107, 2}, {109, 3}, {0, 0}, {0, 0}, {112, 2}, {0, 0}, {0, 0},
	{0, 0}, {114, 8}, {122, 3}, {0, 0}, {0, 0}, {125, 2}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {127, 4}, {131, 3}, {0, 0}, {0, 0},
	{0, 0}, {134, 2}, {0, 0}, {0, 0}, {0, 0}, {136, 4}, {0, 0}, {0, 0},
	{140, 5}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {145, 3}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {148, 3}, {0, 0}, {0, 0}, {151, 2}, {0, 0}, {0, 0}, {153, 4},
	{157, 2}, {159, 2}, {161, 2}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {163, 4}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {167, 4}, {0, 0}, {171, 2}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {173, 10}, {183, 4}, {187, 2}, {189, 4}, {193, 2}, {195, 4},
	{199, 2}, {0, 0}, {201, 2}, {0, 0}, {203, 2}, {205, 2}, {0, 0}, {207, 2},
	{0, 0}, {209, 4}, {213, 2}, {215, 4}, {219, 2}, {221, 4}, {225, 2}, {227, 4},
	{231, 2}, {233, 8}, {241, 2}, {0, 0}, {243, 2}, {0, 0}, {245, 4}, {249, 2},
	{0, 0}, {251, 2}, {0, 0}, {253, 2}, {255, 1}, {0, 0}, {0, 0}, {0, 0},
	{256, 2}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {258, 2}, {0, 0},
	{0, 0}, {0, 0}, {260, 6}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {266, 3}, {0, 0}, {0, 0},
	{269, 2}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {271, 14}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {285, 4}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {289, 7},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {296, 2}, {0, 0},
	{0, 0}, {298, 4}, {302, 2}, {0, 0}, {0, 0}, {0, 0}, {304, 2}, {0, 0},
	{0, 0}, {0, 0}, {306, 4}, {310, 2}, {0, 0}, {0, 0}, {0, 0}, {312, 3},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {315, 6}, {0, 0}, {321, 2},
	{0, 0}, {0, 0}, {323, 2}, {0, 0}, {0, 0}, {0, 0}, {325, 2}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {327, 8}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {335, 3}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {338, 3}, {0, 0}, {0, 0}, {0, 0}, {341, 6},
	{347, 2}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {349, 2}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {351, 3}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {354, 9}, {363, 6}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {369, 2}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{371, 6}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {377, 2}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {379, 5},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{384, 3}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {387, 4}, {0, 0}, {0, 0},
	{391, 6}, {397, 2}, {0, 0}, {0, 0}, {0, 0}, {399, 2}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{401, 4}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {405, 6}, {411, 2}, {0, 0},
	{0, 0}, {0, 0}, {413, 2}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {415, 2}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {417, 2}, {419, 2}, {421, 2}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {423, 3}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {426, 2}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{428, 3}, {0, 0}, {0, 0}, {431, 2}, {0, 0}, {0, 0}, {433, 4}, {437, 2},
	{439, 2}, {441, 2}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {443, 5}, {448, 2}, {450, 2}, {452, 4},
	{456, 2}, {458, 2}, {460, 6}, {466, 4}, {470, 4}, {474, 4}, {478, 2}, {480, 2},
	{482, 2}, {0, 0}, {484, 2}, {486, 2}, {488, 2}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {490, 6}, {496, 2}, {0, 0}, {0, 0}, {0, 0},
	{498, 2}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {500, 6},
	{506, 2}, {0, 0}, {0, 0}, {0, 0}, {508, 2}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{510, 2}, {0, 0}, {0, 0}, {512, 4}, {0, 0}, {0, 0}, {516, 4}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {520, 2}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {522, 6}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{528, 2}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {530, 3}, {0, 0}, {0, 0},
	{0, 0}, {533, 4}, {0, 0}, {0, 0}, {0, 0}, {537, 5}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {542, 2},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {544, 2}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {546, 2}, {0, 0}, {0, 0}, {0, 0}, {548, 4},
	{552, 2}, {0, 0}, {0, 0}, {554, 2}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {556, 5}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {561, 3}, {564, 3}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {567, 5}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
	{0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0}, {0, 0},
}

@(private = "file", rodata)
_LEAF_CASCADE_META := [CSS_PROP_COUNT]_Leaf_Cascade_Meta{
	37 = {lp_family = 21, lp_axis = 1, alias_group = 0}, // background-position-block
	38 = {lp_family = 21, lp_axis = 1, alias_group = 0}, // background-position-inline
	39 = {lp_family = 21, lp_axis = 2, alias_group = 0}, // background-position-x
	40 = {lp_family = 21, lp_axis = 2, alias_group = 0}, // background-position-y
	42 = {lp_family = 22, lp_axis = 1, alias_group = 0}, // background-repeat-block
	43 = {lp_family = 22, lp_axis = 1, alias_group = 0}, // background-repeat-inline
	44 = {lp_family = 22, lp_axis = 2, alias_group = 0}, // background-repeat-x
	45 = {lp_family = 22, lp_axis = 2, alias_group = 0}, // background-repeat-y
	50 = {lp_family = 1, lp_axis = 1, alias_group = 0}, // block-size
	64 = {lp_family = 11, lp_axis = 1, alias_group = 0}, // border-block-end-clip
	65 = {lp_family = 10, lp_axis = 1, alias_group = 0}, // border-block-end-color
	67 = {lp_family = 9, lp_axis = 1, alias_group = 0}, // border-block-end-style
	68 = {lp_family = 8, lp_axis = 1, alias_group = 0}, // border-block-end-width
	70 = {lp_family = 11, lp_axis = 1, alias_group = 0}, // border-block-start-clip
	71 = {lp_family = 10, lp_axis = 1, alias_group = 0}, // border-block-start-color
	73 = {lp_family = 9, lp_axis = 1, alias_group = 0}, // border-block-start-style
	74 = {lp_family = 8, lp_axis = 1, alias_group = 0}, // border-block-start-width
	78 = {lp_family = 11, lp_axis = 2, alias_group = 0}, // border-bottom-clip
	79 = {lp_family = 10, lp_axis = 2, alias_group = 0}, // border-bottom-color
	80 = {lp_family = 12, lp_axis = 2, alias_group = 0}, // border-bottom-left-radius
	82 = {lp_family = 12, lp_axis = 2, alias_group = 0}, // border-bottom-right-radius
	83 = {lp_family = 9, lp_axis = 2, alias_group = 0}, // border-bottom-style
	84 = {lp_family = 8, lp_axis = 2, alias_group = 0}, // border-bottom-width
	89 = {lp_family = 12, lp_axis = 1, alias_group = 0}, // border-end-end-radius
	90 = {lp_family = 12, lp_axis = 1, alias_group = 0}, // border-end-start-radius
	101 = {lp_family = 11, lp_axis = 1, alias_group = 0}, // border-inline-end-clip
	102 = {lp_family = 10, lp_axis = 1, alias_group = 0}, // border-inline-end-color
	104 = {lp_family = 9, lp_axis = 1, alias_group = 0}, // border-inline-end-style
	105 = {lp_family = 8, lp_axis = 1, alias_group = 0}, // border-inline-end-width
	107 = {lp_family = 11, lp_axis = 1, alias_group = 0}, // border-inline-start-clip
	108 = {lp_family = 10, lp_axis = 1, alias_group = 0}, // border-inline-start-color
	110 = {lp_family = 9, lp_axis = 1, alias_group = 0}, // border-inline-start-style
	111 = {lp_family = 8, lp_axis = 1, alias_group = 0}, // border-inline-start-width
	115 = {lp_family = 11, lp_axis = 2, alias_group = 0}, // border-left-clip
	116 = {lp_family = 10, lp_axis = 2, alias_group = 0}, // border-left-color
	118 = {lp_family = 9, lp_axis = 2, alias_group = 0}, // border-left-style
	119 = {lp_family = 8, lp_axis = 2, alias_group = 0}, // border-left-width
	123 = {lp_family = 11, lp_axis = 2, alias_group = 0}, // border-right-clip
	124 = {lp_family = 10, lp_axis = 2, alias_group = 0}, // border-right-color
	126 = {lp_family = 9, lp_axis = 2, alias_group = 0}, // border-right-style
	127 = {lp_family = 8, lp_axis = 2, alias_group = 0}, // border-right-width
	130 = {lp_family = 12, lp_axis = 1, alias_group = 0}, // border-start-end-radius
	131 = {lp_family = 12, lp_axis = 1, alias_group = 0}, // border-start-start-radius
	134 = {lp_family = 11, lp_axis = 2, alias_group = 0}, // border-top-clip
	135 = {lp_family = 10, lp_axis = 2, alias_group = 0}, // border-top-color
	136 = {lp_family = 12, lp_axis = 2, alias_group = 0}, // border-top-left-radius
	138 = {lp_family = 12, lp_axis = 2, alias_group = 0}, // border-top-right-radius
	139 = {lp_family = 9, lp_axis = 2, alias_group = 0}, // border-top-style
	140 = {lp_family = 8, lp_axis = 2, alias_group = 0}, // border-top-width
	142 = {lp_family = 5, lp_axis = 2, alias_group = 0}, // bottom
	152 = {lp_family = 0, lp_axis = 0, alias_group = 9}, // break-after
	153 = {lp_family = 0, lp_axis = 0, alias_group = 8}, // break-before
	154 = {lp_family = 0, lp_axis = 0, alias_group = 10}, // break-inside
	167 = {lp_family = 0, lp_axis = 0, alias_group = 4}, // color-adjust
	175 = {lp_family = 0, lp_axis = 0, alias_group = 3}, // column-gap
	199 = {lp_family = 4, lp_axis = 1, alias_group = 0}, // contain-intrinsic-block-size
	200 = {lp_family = 4, lp_axis = 2, alias_group = 0}, // contain-intrinsic-height
	201 = {lp_family = 4, lp_axis = 1, alias_group = 0}, // contain-intrinsic-inline-size
	203 = {lp_family = 4, lp_axis = 2, alias_group = 0}, // contain-intrinsic-width
	217 = {lp_family = 13, lp_axis = 2, alias_group = 0}, // corner-bottom-left-shape
	219 = {lp_family = 13, lp_axis = 2, alias_group = 0}, // corner-bottom-right-shape
	222 = {lp_family = 13, lp_axis = 1, alias_group = 0}, // corner-end-end-shape
	224 = {lp_family = 13, lp_axis = 1, alias_group = 0}, // corner-end-start-shape
	235 = {lp_family = 13, lp_axis = 1, alias_group = 0}, // corner-start-end-shape
	237 = {lp_family = 13, lp_axis = 1, alias_group = 0}, // corner-start-start-shape
	240 = {lp_family = 13, lp_axis = 2, alias_group = 0}, // corner-top-left-shape
	242 = {lp_family = 13, lp_axis = 2, alias_group = 0}, // corner-top-right-shape
	293 = {lp_family = 0, lp_axis = 0, alias_group = 14}, // flow-tolerance
	304 = {lp_family = 0, lp_axis = 0, alias_group = 5}, // font-stretch
	321 = {lp_family = 0, lp_axis = 0, alias_group = 5}, // font-width
	336 = {lp_family = 0, lp_axis = 0, alias_group = 3}, // grid-column-gap
	341 = {lp_family = 0, lp_axis = 0, alias_group = 2}, // grid-row-gap
	348 = {lp_family = 1, lp_axis = 2, alias_group = 0}, // height
	362 = {lp_family = 1, lp_axis = 1, alias_group = 0}, // inline-size
	366 = {lp_family = 0, lp_axis = 0, alias_group = 6}, // inset-area
	368 = {lp_family = 5, lp_axis = 1, alias_group = 0}, // inset-block-end
	369 = {lp_family = 5, lp_axis = 1, alias_group = 0}, // inset-block-start
	371 = {lp_family = 5, lp_axis = 1, alias_group = 0}, // inset-inline-end
	372 = {lp_family = 5, lp_axis = 1, alias_group = 0}, // inset-inline-start
	383 = {lp_family = 0, lp_axis = 0, alias_group = 14}, // item-slack
	384 = {lp_family = 0, lp_axis = 0, alias_group = 14}, // item-tolerance
	392 = {lp_family = 5, lp_axis = 2, alias_group = 0}, // left
	409 = {lp_family = 6, lp_axis = 1, alias_group = 0}, // margin-block-end
	410 = {lp_family = 6, lp_axis = 1, alias_group = 0}, // margin-block-start
	411 = {lp_family = 6, lp_axis = 2, alias_group = 0}, // margin-bottom
	414 = {lp_family = 6, lp_axis = 1, alias_group = 0}, // margin-inline-end
	415 = {lp_family = 6, lp_axis = 1, alias_group = 0}, // margin-inline-start
	416 = {lp_family = 6, lp_axis = 2, alias_group = 0}, // margin-left
	417 = {lp_family = 6, lp_axis = 2, alias_group = 0}, // margin-right
	418 = {lp_family = 6, lp_axis = 2, alias_group = 0}, // margin-top
	460 = {lp_family = 3, lp_axis = 1, alias_group = 0}, // max-block-size
	461 = {lp_family = 3, lp_axis = 2, alias_group = 0}, // max-height
	462 = {lp_family = 3, lp_axis = 1, alias_group = 0}, // max-inline-size
	464 = {lp_family = 3, lp_axis = 2, alias_group = 0}, // max-width
	465 = {lp_family = 2, lp_axis = 1, alias_group = 0}, // min-block-size
	466 = {lp_family = 2, lp_axis = 2, alias_group = 0}, // min-height
	467 = {lp_family = 2, lp_axis = 1, alias_group = 0}, // min-inline-size
	469 = {lp_family = 2, lp_axis = 2, alias_group = 0}, // min-width
	495 = {lp_family = 14, lp_axis = 1, alias_group = 0}, // overflow-block
	498 = {lp_family = 15, lp_axis = 1, alias_group = 0}, // overflow-clip-margin-block-end
	499 = {lp_family = 15, lp_axis = 1, alias_group = 0}, // overflow-clip-margin-block-start
	500 = {lp_family = 15, lp_axis = 2, alias_group = 0}, // overflow-clip-margin-bottom
	502 = {lp_family = 15, lp_axis = 1, alias_group = 0}, // overflow-clip-margin-inline-end
	503 = {lp_family = 15, lp_axis = 1, alias_group = 0}, // overflow-clip-margin-inline-start
	504 = {lp_family = 15, lp_axis = 2, alias_group = 0}, // overflow-clip-margin-left
	505 = {lp_family = 15, lp_axis = 2, alias_group = 0}, // overflow-clip-margin-right
	506 = {lp_family = 15, lp_axis = 2, alias_group = 0}, // overflow-clip-margin-top
	507 = {lp_family = 14, lp_axis = 1, alias_group = 0}, // overflow-inline
	508 = {lp_family = 0, lp_axis = 0, alias_group = 1}, // overflow-wrap
	509 = {lp_family = 14, lp_axis = 2, alias_group = 0}, // overflow-x
	510 = {lp_family = 14, lp_axis = 2, alias_group = 0}, // overflow-y
	513 = {lp_family = 16, lp_axis = 1, alias_group = 0}, // overscroll-behavior-block
	514 = {lp_family = 16, lp_axis = 1, alias_group = 0}, // overscroll-behavior-inline
	515 = {lp_family = 16, lp_axis = 2, alias_group = 0}, // overscroll-behavior-x
	516 = {lp_family = 16, lp_axis = 2, alias_group = 0}, // overscroll-behavior-y
	519 = {lp_family = 7, lp_axis = 1, alias_group = 0}, // padding-block-end
	520 = {lp_family = 7, lp_axis = 1, alias_group = 0}, // padding-block-start
	521 = {lp_family = 7, lp_axis = 2, alias_group = 0}, // padding-bottom
	523 = {lp_family = 7, lp_axis = 1, alias_group = 0}, // padding-inline-end
	524 = {lp_family = 7, lp_axis = 1, alias_group = 0}, // padding-inline-start
	525 = {lp_family = 7, lp_axis = 2, alias_group = 0}, // padding-left
	526 = {lp_family = 7, lp_axis = 2, alias_group = 0}, // padding-right
	527 = {lp_family = 7, lp_axis = 2, alias_group = 0}, // padding-top
	529 = {lp_family = 0, lp_axis = 0, alias_group = 9}, // page-break-after
	530 = {lp_family = 0, lp_axis = 0, alias_group = 8}, // page-break-before
	531 = {lp_family = 0, lp_axis = 0, alias_group = 10}, // page-break-inside
	547 = {lp_family = 0, lp_axis = 0, alias_group = 6}, // position-area
	549 = {lp_family = 0, lp_axis = 0, alias_group = 7}, // position-try-fallbacks
	550 = {lp_family = 0, lp_axis = 0, alias_group = 7}, // position-try-options
	553 = {lp_family = 0, lp_axis = 0, alias_group = 4}, // print-color-adjust
	565 = {lp_family = 5, lp_axis = 2, alias_group = 0}, // right
	567 = {lp_family = 0, lp_axis = 0, alias_group = 2}, // row-gap
	613 = {lp_family = 17, lp_axis = 1, alias_group = 0}, // scroll-margin-block-end
	614 = {lp_family = 17, lp_axis = 1, alias_group = 0}, // scroll-margin-block-start
	615 = {lp_family = 17, lp_axis = 2, alias_group = 0}, // scroll-margin-bottom
	617 = {lp_family = 17, lp_axis = 1, alias_group = 0}, // scroll-margin-inline-end
	618 = {lp_family = 17, lp_axis = 1, alias_group = 0}, // scroll-margin-inline-start
	619 = {lp_family = 17, lp_axis = 2, alias_group = 0}, // scroll-margin-left
	620 = {lp_family = 17, lp_axis = 2, alias_group = 0}, // scroll-margin-right
	621 = {lp_family = 17, lp_axis = 2, alias_group = 0}, // scroll-margin-top
	625 = {lp_family = 18, lp_axis = 1, alias_group = 0}, // scroll-padding-block-end
	626 = {lp_family = 18, lp_axis = 1, alias_group = 0}, // scroll-padding-block-start
	627 = {lp_family = 18, lp_axis = 2, alias_group = 0}, // scroll-padding-bottom
	629 = {lp_family = 18, lp_axis = 1, alias_group = 0}, // scroll-padding-inline-end
	630 = {lp_family = 18, lp_axis = 1, alias_group = 0}, // scroll-padding-inline-start
	631 = {lp_family = 18, lp_axis = 2, alias_group = 0}, // scroll-padding-left
	632 = {lp_family = 18, lp_axis = 2, alias_group = 0}, // scroll-padding-right
	633 = {lp_family = 18, lp_axis = 2, alias_group = 0}, // scroll-padding-top
	644 = {lp_family = 19, lp_axis = 1, alias_group = 0}, // scroll-start-block
	645 = {lp_family = 19, lp_axis = 1, alias_group = 0}, // scroll-start-inline
	647 = {lp_family = 20, lp_axis = 1, alias_group = 0}, // scroll-start-target-block
	648 = {lp_family = 20, lp_axis = 1, alias_group = 0}, // scroll-start-target-inline
	649 = {lp_family = 20, lp_axis = 2, alias_group = 0}, // scroll-start-target-x
	650 = {lp_family = 20, lp_axis = 2, alias_group = 0}, // scroll-start-target-y
	651 = {lp_family = 19, lp_axis = 2, alias_group = 0}, // scroll-start-x
	652 = {lp_family = 19, lp_axis = 2, alias_group = 0}, // scroll-start-y
	682 = {lp_family = 0, lp_axis = 0, alias_group = 16}, // stroke-align
	683 = {lp_family = 0, lp_axis = 0, alias_group = 16}, // stroke-alignment
	686 = {lp_family = 0, lp_axis = 0, alias_group = 15}, // stroke-dash-corner
	687 = {lp_family = 0, lp_axis = 0, alias_group = 17}, // stroke-dash-justify
	688 = {lp_family = 0, lp_axis = 0, alias_group = 17}, // stroke-dashadjust
	690 = {lp_family = 0, lp_axis = 0, alias_group = 15}, // stroke-dashcorner
	710 = {lp_family = 0, lp_axis = 0, alias_group = 13}, // text-box-edge
	726 = {lp_family = 0, lp_axis = 0, alias_group = 13}, // text-edge
	740 = {lp_family = 0, lp_axis = 0, alias_group = 11}, // text-space-collapse
	741 = {lp_family = 0, lp_axis = 0, alias_group = 12}, // text-space-trim
	760 = {lp_family = 5, lp_axis = 2, alias_group = 0}, // top
	797 = {lp_family = 0, lp_axis = 0, alias_group = 11}, // white-space-collapse
	798 = {lp_family = 0, lp_axis = 0, alias_group = 12}, // white-space-trim
	800 = {lp_family = 1, lp_axis = 2, alias_group = 0}, // width
	805 = {lp_family = 0, lp_axis = 0, alias_group = 1}, // word-wrap
}
