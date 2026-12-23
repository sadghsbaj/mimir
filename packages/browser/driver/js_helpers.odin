#+vet explicit-allocators
package browser_driver

// Anonymous JS IIFEs executed via Runtime.evaluate / Runtime.callFunctionOn.
// All dynamic locator parameters are passed strictly as JSON values (zero JS string injection).

// Source URL tag appended to Mimir-internal CDP helper scripts so V8 CPU/heap profiles
// separate Mimir harness overhead from application code.
MIMIR_CDP_SOURCE_URL_COMMENT :: "\n//# sourceURL=__mimir_cdp__.js\n"

// Query all matching elements for a parsed locator chain, piercing nested open Shadow DOM
// and same-origin iframes.
// Invoked as: (<JS_LOCATOR_RESOLVE_FN>)(<locator_json>, <return_element_bool>, <find_xorigin_split_bool>)
// When return_element == false: returns { count, candidates: [...], invalid_css?: string }.
// When return_element == true: returns the single matched DOM Element (or null if count != 1).
// When find_xorigin_split == true: stops at the first cross-origin <iframe> prefix and returns
// either { xorigin: true, split_index, src } (returnEl == false) or the <iframe> Element (returnEl == true).
JS_LOCATOR_RESOLVE_FN :: `(function(spec, returnEl, findXOriginSplit) {
	function norm(s) {
		return String(s == null ? "" : s).replace(/\s+/g, " ").trim();
	}
	var SKIP_TAGS = { SCRIPT: 1, STYLE: 1, NOSCRIPT: 1, TEMPLATE: 1, HEAD: 1, TITLE: 1 };
	function isSubtreeExcluded(el) {
		if (!el || el.nodeType !== 1) return false;
		if (SKIP_TAGS[el.tagName]) return true;
		if (el.hidden) return true;
		if (el.getAttribute && el.getAttribute("aria-hidden") === "true") return true;
		var win = el.ownerDocument && el.ownerDocument.defaultView;
		if (win && win.getComputedStyle) {
			var cs = win.getComputedStyle(el);
			if (cs && (cs.display === "none" || cs.visibility === "hidden" || cs.visibility === "collapse")) {
				return true;
			}
		}
		return false;
	}
	function collectAll(root, out, skipHidden) {
		if (!root) return;
		var stack = [root];
		while (stack.length > 0) {
			var cur = stack.pop();
			if (cur !== root && cur.nodeType === 1) {
				if (skipHidden && isSubtreeExcluded(cur)) continue;
				out.push(cur);
			}
			// Traverse same-origin iframe documents cleanly (including when root itself is an <iframe>).
			if (cur.tagName === "IFRAME") {
				try {
					if (cur.contentDocument && cur.contentDocument.documentElement) {
						stack.push(cur.contentDocument);
					}
				} catch (e) {}
			}
			if (cur.shadowRoot) {
				stack.push(cur.shadowRoot);
			}
			var children = cur.children || [];
			for (var i = children.length - 1; i >= 0; i--) {
				stack.push(children[i]);
			}
		}
	}
	function implicitRole(el) {
		var explicit = el.getAttribute && el.getAttribute("role");
		if (explicit) return explicit.trim().toLowerCase().split(/\s+/)[0];
		var tag = (el.tagName || "").toLowerCase();
		if (tag === "button") return "button";
		if (tag === "a" && el.hasAttribute("href")) return "link";
		if (tag === "textarea") return "textbox";
		if (tag === "select") return el.multiple ? "listbox" : "combobox";
		if (tag === "option") return "option";
		if (tag === "img") return "img";
		if (tag === "nav") return "navigation";
		if (tag === "main") return "main";
		if (tag === "header") return "banner";
		if (tag === "footer") return "contentinfo";
		if (tag === "form") return "form";
		if (tag === "ul" || tag === "ol") return "list";
		if (tag === "li") return "listitem";
		if (tag === "table") return "table";
		if (tag === "tr") return "row";
		if (tag === "td") return "cell";
		if (tag === "th") return "columnheader";
		if (tag === "dialog") return "dialog";
		if (tag === "h1" || tag === "h2" || tag === "h3" || tag === "h4" || tag === "h5" || tag === "h6") return "heading";
		if (tag === "input") {
			var t = (el.getAttribute("type") || "text").toLowerCase();
			if (t === "hidden" || t === "file" || t === "color" || t === "date" ||
			    t === "time" || t === "datetime-local" || t === "month" || t === "week") return "";
			if (t === "button" || t === "submit" || t === "reset" || t === "image") return "button";
			if (t === "checkbox") return "checkbox";
			if (t === "radio") return "radio";
			if (t === "search") return "searchbox";
			if (t === "number") return "spinbutton";
			if (t === "range") return "slider";
			return "textbox";
		}
		return "";
	}
	function headingLevel(el) {
		var al = el.getAttribute && el.getAttribute("aria-level");
		if (al) return parseInt(al, 10) || 0;
		var tag = (el.tagName || "").toLowerCase();
		if (tag.length === 2 && tag[0] === "h") {
			var n = parseInt(tag[1], 10);
			if (n >= 1 && n <= 6) return n;
		}
		return 0;
	}
	var LABELABLE_ROLES = {
		textbox: 1,
		combobox: 1,
		listbox: 1,
		spinbutton: 1,
		searchbox: 1,
		checkbox: 1,
		radio: 1,
		"switch": 1,
		slider: 1
	};
	function isLabelableControl(el) {
		if (!el || el.nodeType !== 1) return false;
		var tag = (el.tagName || "").toLowerCase();
		if (tag === "input") {
			var itype = (el.getAttribute("type") || "text").toLowerCase();
			return itype !== "hidden";
		}
		if (tag === "textarea" || tag === "select" || tag === "button" ||
		    tag === "meter" || tag === "output" || tag === "progress") {
			return true;
		}
		var ce = el.getAttribute && el.getAttribute("contenteditable");
		if (ce != null) {
			var cel = ce.trim().toLowerCase();
			if (cel === "" || cel === "true" || cel === "plaintext-only") return true;
		}
		var explicitRole = el.getAttribute && el.getAttribute("role");
		if (explicitRole) {
			var r0 = explicitRole.trim().toLowerCase().split(/\s+/)[0];
			if (LABELABLE_ROLES[r0]) return true;
		}
		return false;
	}
	function ariaLabelledByText(el) {
		var labelledBy = el.getAttribute && el.getAttribute("aria-labelledby");
		if (!labelledBy) return "";
		var root = el.getRootNode ? el.getRootNode() : el.ownerDocument;
		var doc = el.ownerDocument || document;
		var ids = labelledBy.trim().split(/\s+/);
		var parts = [];
		for (var i = 0; i < ids.length; i++) {
			if (!ids[i]) continue;
			var ref = null;
			if (root && typeof root.getElementById === "function") {
				ref = root.getElementById(ids[i]);
			} else if (root && root.querySelector) {
				try { ref = root.querySelector('[id="' + CSS.escape(ids[i]) + '"]'); } catch (e) {}
			} else if (doc && typeof doc.getElementById === "function") {
				ref = doc.getElementById(ids[i]);
			}
			if (ref) {
				var rt = norm(ref.innerText || ref.textContent);
				if (rt) parts.push(rt);
			}
		}
		return parts.join(" ");
	}
	function labelNodeText(lbl) {
		if (!lbl) return "";
		// Exclude embedded <select> option text inside wrapping <label> elements.
		var parts = [];
		for (var i = 0; i < lbl.childNodes.length; i++) {
			var n = lbl.childNodes[i];
			if (n.nodeType === 3) {
				var t = norm(n.textContent);
				if (t) parts.push(t);
			} else if (n.nodeType === 1) {
				var tg = (n.tagName || "").toLowerCase();
				if (tg !== "select" && tg !== "input" && tg !== "textarea" && tg !== "option") {
					var et = norm(n.innerText || n.textContent);
					if (et) parts.push(et);
				}
			}
		}
		return norm(parts.join(" "));
	}
	function labelTextFor(el) {
		if (!isLabelableControl(el)) return "";
		if (el.labels && el.labels.length > 0) {
			var parts = [];
			for (var i = 0; i < el.labels.length; i++) {
				var t = labelNodeText(el.labels[i]);
				if (t) parts.push(t);
			}
			if (parts.length > 0) return parts.join(" ");
		}
		if (el.id) {
			var root = el.getRootNode ? el.getRootNode() : el.ownerDocument;
			if (root && root.querySelector) {
				var lbl = root.querySelector('label[for="' + CSS.escape(el.id) + '"]');
				if (lbl) return labelNodeText(lbl);
			}
		}
		var parent = el.parentElement && el.parentElement.closest && el.parentElement.closest("label");
		if (parent && (!parent.control || parent.control === el)) return labelNodeText(parent);
		return "";
	}
	function accessibleName(el) {
		var ariaLabel = el.getAttribute && el.getAttribute("aria-label");
		if (ariaLabel) return norm(ariaLabel);
		var alb = ariaLabelledByText(el);
		if (alb) return alb;
		var lt = labelTextFor(el);
		if (lt) return lt;
		var alt = el.getAttribute && el.getAttribute("alt");
		if (alt) return norm(alt);
		var ph = el.getAttribute && el.getAttribute("placeholder");
		var tag = (el.tagName || "").toLowerCase();
		if (tag === "input") {
			var t = (el.getAttribute("type") || "text").toLowerCase();
			if ((t === "button" || t === "submit" || t === "reset") && el.value) return norm(el.value);
			if (ph) return norm(ph);
			return "";
		}
		if (tag === "textarea") return ph ? norm(ph) : "";
		if (tag === "select") {
			var title0 = el.getAttribute && el.getAttribute("title");
			return title0 ? norm(title0) : "";
		}
		var txt = norm(el.innerText || el.textContent);
		if (txt) return txt;
		var title = el.getAttribute && el.getAttribute("title");
		if (title) return norm(title);
		return "";
	}
	function matchName(actual, expected, exact, substr) {
		var a = norm(actual);
		var e = norm(expected);
		if (exact) {
			return substr ? (a.indexOf(e) >= 0) : (a === e);
		}
		if (substr) return a.toLowerCase().indexOf(e.toLowerCase()) >= 0;
		return a.toLowerCase() === e.toLowerCase();
	}
	function isElDisabled(el) {
		return Boolean(el.disabled ||
			(el.getAttribute && el.getAttribute("aria-disabled") === "true") ||
			(el.closest && el.closest("fieldset[disabled]")));
	}
	var cssError = "";
	var tidAttr = (spec && spec.testid_attr) ? spec.testid_attr : "data-testid";
	function querySegment(roots, seg) {
		if (seg.kind === "first") return roots.length > 0 ? [roots[0]] : [];
		if (seg.kind === "last") return roots.length > 0 ? [roots[roots.length - 1]] : [];
		if (seg.kind === "nth") {
			var idx = seg.nth < 0 ? roots.length + seg.nth : seg.nth;
			return (idx >= 0 && idx < roots.length) ? [roots[idx]] : [];
		}
		var out = [];
		var seen = new Set();
		for (var r = 0; r < roots.length; r++) {
			var root = roots[r];
			if (seg.kind === "css") {
				var qRoots = [root];
				if (root.shadowRoot) qRoots.push(root.shadowRoot);
				if (root.tagName === "IFRAME") {
					try { if (root.contentDocument) qRoots.push(root.contentDocument); } catch (e) {}
				}
				var allEls = [];
				collectAll(root, allEls, false);
				for (var j = 0; j < allEls.length; j++) {
					if (allEls[j].shadowRoot) qRoots.push(allEls[j].shadowRoot);
					if (allEls[j].tagName === "IFRAME") {
						try { if (allEls[j].contentDocument) qRoots.push(allEls[j].contentDocument); } catch (e) {}
					}
				}
				for (var q = 0; q < qRoots.length; q++) {
					if (!qRoots[q] || !qRoots[q].querySelectorAll) continue;
					try {
						var found = qRoots[q].querySelectorAll(seg.value);
						for (var k = 0; k < found.length; k++) {
							if (!seen.has(found[k])) {
								seen.add(found[k]);
								out.push(found[k]);
							}
						}
					} catch (e) {
						if (e && e.name === "SyntaxError") {
							cssError = String(e.message || "invalid CSS selector");
							return [];
						}
					}
				}
				continue;
			}
			var pool = [];
			var skipHidden = (seg.kind === "text" || seg.kind === "role");
			collectAll(root, pool, skipHidden);
			for (var i = 0; i < pool.length; i++) {
				var el = pool[i];
				if (seen.has(el)) continue;
				var ok = false;
				if (seg.kind === "frame") {
					if ((el.tagName || "").toUpperCase() === "IFRAME") {
						var fsrc = (el.getAttribute && el.getAttribute("src")) || el.src || "";
						var fhref = "";
						try {
							if (el.contentDocument && el.contentDocument.location) {
								fhref = el.contentDocument.location.href || "";
							}
						} catch (e) {}
						if ((fsrc && fsrc.indexOf(seg.value) >= 0) || (fhref && fhref.indexOf(seg.value) >= 0)) {
							ok = true;
						}
					}
				} else if (seg.kind === "testid") {
					ok = el.getAttribute && el.getAttribute(tidAttr) === seg.value;
				} else if (seg.kind === "placeholder") {
					var p = el.getAttribute && el.getAttribute("placeholder");
					ok = p != null && matchName(p, seg.value, seg.exact, !seg.exact);
				} else if (seg.kind === "label") {
					if (isLabelableControl(el)) {
						var lt = labelTextFor(el);
						if (lt.length > 0 && matchName(lt, seg.value, seg.exact, !seg.exact)) {
							ok = true;
						}
						if (!ok) {
							var al = norm(el.getAttribute && el.getAttribute("aria-label"));
							if (al.length > 0 && matchName(al, seg.value, seg.exact, !seg.exact)) {
								ok = true;
							}
						}
						if (!ok) {
							var alb = ariaLabelledByText(el);
							if (alb.length > 0 && matchName(alb, seg.value, seg.exact, !seg.exact)) {
								ok = true;
							}
						}
					}
				} else if (seg.kind === "text") {
					var elTxt = norm(el.innerText || el.textContent);
					if (elTxt.length > 0 && matchName(elTxt, seg.value, seg.exact, !seg.exact)) {
						var childMatches = false;
						for (var c = 0; c < el.children.length; c++) {
							if (isSubtreeExcluded(el.children[c])) continue;
							var ct = norm(el.children[c].innerText || el.children[c].textContent);
							if (ct.length > 0 && matchName(ct, seg.value, seg.exact, !seg.exact)) {
								childMatches = true;
								break;
							}
						}
						ok = !childMatches;
					}
				} else if (seg.kind === "role") {
					var role = implicitRole(el);
					if (role === seg.role) {
						ok = true;
						if (seg.has_name) {
							ok = matchName(accessibleName(el), seg.name, seg.exact, seg.name_contains);
						}
						if (ok && seg.has_checked) {
							var chk = Boolean(el.checked || el.getAttribute("aria-checked") === "true");
							ok = chk === seg.checked;
						}
						if (ok && seg.has_disabled) {
							ok = isElDisabled(el) === seg.disabled;
						}
						if (ok && seg.has_level) {
							ok = headingLevel(el) === seg.level;
						}
						if (ok && seg.has_pressed) {
							var prs = el.getAttribute("aria-pressed") === "true";
							ok = prs === seg.pressed;
						}
					}
				}
				if (ok) {
					seen.add(el);
					out.push(el);
				}
			}
		}
		return out;
	}
	var current = [document];
	for (var s = 0; s < spec.segments.length; s++) {
		current = querySegment(current, spec.segments[s]);
		if (cssError || current.length === 0) break;
		if (findXOriginSplit && s < spec.segments.length - 1) {
			if (current.length === 1 && (current[0].tagName || "").toUpperCase() === "IFRAME") {
				var hasSameOriginDoc = false;
				try {
					hasSameOriginDoc = Boolean(current[0].contentDocument && current[0].contentDocument.documentElement);
				} catch (e) {}
				if (!hasSameOriginDoc) {
					if (returnEl) return current[0];
					return {
						xorigin: true,
						split_index: s + 1,
						src: current[0].src || (current[0].getAttribute && current[0].getAttribute("src")) || ""
					};
				}
			} else if (current.length > 1) {
				var xoriginCount = 0;
				for (var xi = 0; xi < current.length; xi++) {
					if ((current[xi].tagName || "").toUpperCase() === "IFRAME") {
						var xSame = false;
						try {
							xSame = Boolean(current[xi].contentDocument && current[xi].contentDocument.documentElement);
						} catch (e) {}
						if (!xSame) xoriginCount++;
					}
				}
				if (xoriginCount >= 2) {
					if (returnEl) return null;
					return {
						xorigin: true,
						ambiguous: true,
						count: xoriginCount,
						split_index: s + 1
					};
				}
			}
		}
	}
	if (findXOriginSplit) {
		return returnEl ? null : { xorigin: false };
	}
	if (returnEl) {
		return (!cssError && current.length === 1) ? current[0] : null;
	}
	if (cssError) {
		return { count: 0, invalid_css: cssError, candidates: [] };
	}
	var cands = [];
	var limit = Math.min(current.length, 5);
	for (var i = 0; i < limit; i++) {
		var el = current[i];
		cands.push({
			tag: (el.tagName || "").toLowerCase(),
			role: implicitRole(el),
			name: accessibleName(el).slice(0, 80),
			id: el.id || "",
			text: norm(el.innerText || el.textContent).slice(0, 60)
		});
	}
	return { count: current.length, candidates: cands };
})`

// Actionability inspection + scrollIntoView + 2-rAF stability check with 50ms hidden fallback (Concept B6).
// B-P0-2 & B-P1-4: Returns BOTH top-viewport coords (x, y for Input.dispatchMouseEvent) AND
// top-document coords (doc_x, doc_y for DOM.getNodeForLocation; doc_left, doc_top for Page.captureScreenshot),
// accumulating ancestor same-origin iframe offsets cleanly!
JS_CHECK_ACTIONABLE_FN :: `async function(needScroll, needStable, forceCenterScroll) {
	var el = this;
	if (!el || !el.isConnected) {
		return { connected: false };
	}
	var elDoc = el.ownerDocument || document;
	var elWin = elDoc.defaultView || window;
	function isVisibleNow(node) {
		var doc = node.ownerDocument || document;
		var win = doc.defaultView || window;
		var cur = node;
		var guard = 0;
		while (cur && cur.nodeType === 1 && guard < 128) {
			guard++;
			var style = win.getComputedStyle(cur);
			if (!style || style.display === "none" || style.visibility === "hidden" ||
			    style.visibility === "collapse" || parseFloat(style.opacity) === 0) {
				return false;
			}
			cur = cur.parentElement || (cur.getRootNode && cur.getRootNode().host) || null;
		}
		var r = node.getBoundingClientRect();
		return r.width > 0 && r.height > 0;
	}
	if (!isVisibleNow(el)) {
		return { connected: true, visible: false };
	}
	var needsParentOffset = false;
	function getTopViewportRect(node) {
		var r = node.getBoundingClientRect();
		var left = r.left;
		var top = r.top;
		var win = (node.ownerDocument && node.ownerDocument.defaultView) || window;
		var guard = 0;
		while (win && win !== window.top && guard < 32) {
			guard++;
			var fe = null;
			try { fe = win.frameElement; } catch (e) { needsParentOffset = true; break; }
			if (!fe) { needsParentOffset = true; break; }
			var fr = fe.getBoundingClientRect();
			var fcs = fe.ownerDocument.defaultView.getComputedStyle(fe);
			var bl = parseFloat(fcs.borderLeftWidth) || 0;
			var bt = parseFloat(fcs.borderTopWidth) || 0;
			var pl = parseFloat(fcs.paddingLeft) || 0;
			var pt = parseFloat(fcs.paddingTop) || 0;
			left += fr.left + bl + pl;
			top += fr.top + bt + pt;
			win = fe.ownerDocument.defaultView;
		}
		return { left: left, top: top, right: left + r.width, bottom: top + r.height, width: r.width, height: r.height };
	}
	function getSafeTopWin(fallbackWin) {
		try {
			var tw = window.top;
			if (tw && typeof tw.innerWidth === "number") {
				return tw;
			}
		} catch (e) {}
		return fallbackWin || window;
	}
	if (needScroll) {
		var r0 = getTopViewportRect(el);
		var scrollWin = getSafeTopWin(elWin);
		var vw = scrollWin.innerWidth || window.innerWidth;
		var vh = scrollWin.innerHeight || window.innerHeight;
		var tall = r0.height > vh || r0.width > vw;
		var hasOverlap = r0.bottom > 0 && r0.top < vh && r0.right > 0 && r0.left < vw;
		var fullyInView = r0.top >= 0 && r0.left >= 0 && r0.bottom <= vh && r0.right <= vw;
		var shouldScroll = forceCenterScroll || (tall ? !hasOverlap : !fullyInView);
		if (shouldScroll && el.scrollIntoView) {
			el.scrollIntoView({ block: "center", inline: "center", behavior: "instant" });
		}
	}
	function nextFrame() {
		return new Promise(function(resolve) {
			if (document.hidden) {
				setTimeout(resolve, 50);
				return;
			}
			var done = false;
			var timer = setTimeout(function() {
				if (!done) { done = true; resolve(); }
			}, 50);
			requestAnimationFrame(function() {
				if (!done) { done = true; clearTimeout(timer); resolve(); }
			});
		});
	}
	var stable = true;
	var r1 = getTopViewportRect(el);
	if (needStable) {
		await nextFrame();
		var r2 = getTopViewportRect(el);
		await nextFrame();
		var r3 = getTopViewportRect(el);
		stable = Math.abs(r1.left - r2.left) < 0.5 && Math.abs(r1.top - r2.top) < 0.5 &&
		         Math.abs(r2.left - r3.left) < 0.5 && Math.abs(r2.top - r3.top) < 0.5 &&
		         Math.abs(r2.width - r3.width) < 0.5 && Math.abs(r2.height - r3.height) < 0.5;
		r1 = r3;
	}
	if (!el.isConnected || !isVisibleNow(el)) {
		return { connected: Boolean(el.isConnected), visible: false };
	}
	var tag = (el.tagName || "").toLowerCase();
	var disabled = Boolean(el.disabled || el.getAttribute("aria-disabled") === "true" ||
		(el.closest && el.closest("fieldset[disabled]")));
	// B-P0-10: Exclude <select> from text-editable controls!
	var inputType = tag === "input" ? (el.getAttribute("type") || "text").toLowerCase() : "";
	var nonEditableInput = (inputType === "checkbox" || inputType === "radio" || inputType === "button" ||
		inputType === "submit" || inputType === "reset" || inputType === "file" || inputType === "hidden" ||
		inputType === "image");
	var editable = !disabled && (
		Boolean(el.isContentEditable) ||
		(tag === "textarea" && !el.readOnly) ||
		(tag === "input" && !el.readOnly && !nonEditableInput)
	);
	var specialValueInput = tag === "input" && (
		inputType === "date" || inputType === "time" || inputType === "datetime-local" ||
		inputType === "month" || inputType === "week" || inputType === "color" || inputType === "range"
	);
	// Clamp click/hit point to visible intersection with viewport (handles tall elements cleanly).
	var topWin = getSafeTopWin(elWin);
	var vw2 = topWin.innerWidth || window.innerWidth;
	var vh2 = topWin.innerHeight || window.innerHeight;
	var visL = Math.max(0, r1.left);
	var visT = Math.max(0, r1.top);
	var visR = Math.min(vw2, r1.right);
	var visB = Math.min(vh2, r1.bottom);
	var cx = (visR > visL) ? (visL + visR) / 2 : (r1.left + r1.width / 2);
	var cy = (visB > visT) ? (visT + visB) / 2 : (r1.top + r1.height / 2);
	var sx = topWin.scrollX || 0;
	var sy = topWin.scrollY || 0;
	return {
		connected: true,
		visible: true,
		stable: stable,
		enabled: !disabled,
		editable: editable,
		special_value_input: specialValueInput,
		needs_parent_offset: needsParentOffset,
		x: cx,
		y: cy,
		doc_x: cx + sx,
		doc_y: cy + sy,
		left: r1.left,
		top: r1.top,
		doc_left: r1.left + sx,
		doc_top: r1.top + sy,
		width: r1.width,
		height: r1.height,
		tag: tag,
		checked: Boolean(el.checked || el.getAttribute("aria-checked") === "true"),
		value: el.value != null ? String(el.value) : "",
		text: String(el.innerText || el.textContent || "").trim()
	};
}` + MIMIR_CDP_SOURCE_URL_COMMENT

// Hit-test verification: checks whether `hitNode` (from DOM.getNodeForLocation with
// includeUserAgentShadowDOM: true) is the target element, inside it, inside its shadow tree,
// or inside a <label> whose `.control` is the target element!
JS_HIT_NODE_MATCHES_FN :: `function(hitNode) {
	var target = this;
	if (!target || !hitNode) return false;
	var cur = hitNode;
	var guard = 0;
	while (cur && guard < 128) {
		guard++;
		if (cur === target) return true;
		if (target.contains && target.contains(cur)) return true;
		if (cur.tagName === "LABEL" && cur.control === target) return true;
		if (cur.nodeType === 1 && cur.closest) {
			var lbl = cur.closest("label");
			if (lbl && lbl.control === target) return true;
		}
		if (cur.parentNode) {
			cur = cur.parentNode;
		} else if (cur.host) {
			cur = cur.host;
		} else {
			break;
		}
	}
	return false;
}` + MIMIR_CDP_SOURCE_URL_COMMENT

// Pseudo-element / unresolvable CDP hit-test fallback: walks from the top document down through
// open shadow roots and same-origin iframes via `elementFromPoint(topX, topY)` (which returns
// the originating DOM Element rather than ::before/::after pseudo-elements) while STILL strictly
// rejecting any real occluding element (modal overlays, sticky headers, sibling overlays).
JS_ELEMENT_FROM_POINT_MATCHES_FN :: `function(topX, topY) {
	var target = this;
	if (!target || !target.isConnected) return false;
	function matchesTarget(hit) {
		var cur = hit;
		var guard = 0;
		while (cur && guard < 128) {
			guard++;
			if (cur === target) return true;
			if (target.contains && target.contains(cur)) return true;
			if (cur.tagName === "LABEL" && cur.control === target) return true;
			if (cur.nodeType === 1 && cur.closest) {
				var lbl = cur.closest("label");
				if (lbl && lbl.control === target) return true;
			}
			if (cur.parentNode) {
				cur = cur.parentNode;
			} else if (cur.host) {
				cur = cur.host;
			} else {
				break;
			}
		}
		return false;
	}
	var topDoc = null;
	try { topDoc = window.top && window.top.document; } catch (e) {}
	var curRoot = topDoc || target.ownerDocument || document;
	var px = topX;
	var py = topY;
	if (!topDoc && target.ownerDocument && target.ownerDocument !== document) {
		var r = target.getBoundingClientRect();
		px = r.left + r.width / 2;
		py = r.top + r.height / 2;
	}
	for (var depth = 0; depth < 32; depth++) {
		if (!curRoot || !curRoot.elementFromPoint) return false;
		var hit = curRoot.elementFromPoint(px, py);
		if (!hit) return false;
		if (matchesTarget(hit)) return true;
		if (hit.shadowRoot && hit.shadowRoot !== curRoot && hit.shadowRoot.elementFromPoint) {
			curRoot = hit.shadowRoot;
			continue;
		}
		if (hit.tagName === "IFRAME") {
			try {
				if (hit.contentDocument) {
					var fr = hit.getBoundingClientRect();
					var fwin = (hit.ownerDocument && hit.ownerDocument.defaultView) || window;
					var fcs = fwin.getComputedStyle(hit);
					var bl = parseFloat(fcs.borderLeftWidth) || 0;
					var bt = parseFloat(fcs.borderTopWidth) || 0;
					var pl = parseFloat(fcs.paddingLeft) || 0;
					var pt = parseFloat(fcs.paddingTop) || 0;
					px -= (fr.left + bl + pl);
					py -= (fr.top + bt + pt);
					curRoot = hit.contentDocument;
					continue;
				}
			} catch (e) {
				return false;
			}
		}
		return false;
	}
	return false;
}` + MIMIR_CDP_SOURCE_URL_COMMENT

// Focus element and select all existing content (for controlled React/Svelte/Vue inputs + contenteditable).
JS_FOCUS_AND_SELECT_FN :: `function(selectAll) {
	var el = this;
	if (el.focus) el.focus();
	if (selectAll) {
		var tag = (el.tagName || "").toLowerCase();
		if (tag === "input" || tag === "textarea") {
			if (typeof el.select === "function") {
				try { el.select(); } catch (e) {}
			}
			if (typeof el.setSelectionRange === "function") {
				try { el.setSelectionRange(0, String(el.value || "").length); } catch (e) {}
			}
		} else if (el.isContentEditable) {
			var doc = el.ownerDocument || document;
			var win = doc.defaultView || window;
			var sel = win.getSelection && win.getSelection();
			if (sel && doc.createRange) {
				var range = doc.createRange();
				range.selectNodeContents(el);
				sel.removeAllRanges();
				sel.addRange(range);
			}
		}
	}
	return true;
}` + MIMIR_CDP_SOURCE_URL_COMMENT

// Dispatch change event after Input.insertText / Backspace fill.
JS_DISPATCH_CHANGE_FN :: `function() {
	var el = this;
	if (el && el.dispatchEvent) {
		el.dispatchEvent(new Event("change", { bubbles: true }));
	}
	return true;
}` + MIMIR_CDP_SOURCE_URL_COMMENT

// Set value on special non-text HTML inputs (date/time/color/range) using native prototype setter
// so React/Svelte/Vue controlled value trackers observe the update!
JS_SET_SPECIAL_VALUE_FN :: `function(val) {
	var el = this;
	if (!el) return false;
	if (el.focus) el.focus();
	var proto = Object.getPrototypeOf(el);
	var desc = proto && Object.getOwnPropertyDescriptor(proto, "value");
	if (desc && desc.set) {
		desc.set.call(el, val);
	} else {
		el.value = val;
	}
	el.dispatchEvent(new Event("input", { bubbles: true }));
	el.dispatchEvent(new Event("change", { bubbles: true }));
	return true;
}` + MIMIR_CDP_SOURCE_URL_COMMENT

// Select a non-disabled option on a <select> element by value or visible label.
// Returns "ok", "disabled", "not_select", or "not_found".
JS_SELECT_OPTION_FN :: `function(targetVal) {
	var el = this;
	if (!el || (el.tagName || "").toLowerCase() !== "select") return "not_select";
	var matchedDisabled = false;
	for (var i = 0; i < el.options.length; i++) {
		var opt = el.options[i];
		if (opt.value === targetVal || opt.text.trim() === targetVal) {
			var optDisabled = Boolean(opt.disabled || (opt.closest && opt.closest("optgroup[disabled]")));
			if (optDisabled) {
				matchedDisabled = true;
				continue;
			}
			el.selectedIndex = i;
			el.dispatchEvent(new Event("input", { bubbles: true }));
			el.dispatchEvent(new Event("change", { bubbles: true }));
			return "ok";
		}
	}
	return matchedDisabled ? "disabled" : "not_found";
}` + MIMIR_CDP_SOURCE_URL_COMMENT

// Compute a parent <iframe> element's content-box offset in top-viewport and top-document coordinates,
// optionally scrolling the parent window/container so `(frame_left + localX, frame_top + localY)` is
// inside the viewport (handles offscreen iframes, partially-visible tall iframes, and forceCenter retries!).
JS_GET_IFRAME_CONTENT_OFFSET_FN :: `function(needScroll, localX, localY, forceCenter) {
	var el = this;
	if (!el || !el.isConnected) return { connected: false };
	var doc = el.ownerDocument || document;
	var win = doc.defaultView || window;
	var cur = el;
	var guard = 0;
	while (cur && cur.nodeType === 1 && guard < 128) {
		guard++;
		var st = win.getComputedStyle(cur);
		if (!st || st.display === "none" || st.visibility === "hidden" ||
		    st.visibility === "collapse" || parseFloat(st.opacity) === 0) {
			return { connected: true, visible: false };
		}
		cur = cur.parentElement || (cur.getRootNode && cur.getRootNode().host) || null;
	}
	function getRect(node) {
		var r = node.getBoundingClientRect();
		var cs = (node.ownerDocument && node.ownerDocument.defaultView || window).getComputedStyle(node);
		var left = r.left + (parseFloat(cs.borderLeftWidth) || 0) + (parseFloat(cs.paddingLeft) || 0);
		var top = r.top + (parseFloat(cs.borderTopWidth) || 0) + (parseFloat(cs.paddingTop) || 0);
		var w = (node.ownerDocument && node.ownerDocument.defaultView) || window;
		var g = 0;
		while (w && w !== window.top && g < 32) {
			g++;
			var fe = null;
			try { fe = w.frameElement; } catch (e) { break; }
			if (!fe) break;
			var fr = fe.getBoundingClientRect();
			var fcs = fe.ownerDocument.defaultView.getComputedStyle(fe);
			left += fr.left + (parseFloat(fcs.borderLeftWidth) || 0) + (parseFloat(fcs.paddingLeft) || 0);
			top += fr.top + (parseFloat(fcs.borderTopWidth) || 0) + (parseFloat(fcs.paddingTop) || 0);
			w = fe.ownerDocument.defaultView;
		}
		return { left: left, top: top, width: r.width, height: r.height };
	}
	var r0 = getRect(el);
	if (r0.width <= 0 || r0.height <= 0) {
		return { connected: true, visible: false };
	}
	var topWin = win;
	try {
		if (window.top && typeof window.top.innerWidth === "number") topWin = window.top;
	} catch (e) {}
	if (needScroll) {
		var vw = topWin.innerWidth || window.innerWidth;
		var vh = topWin.innerHeight || window.innerHeight;
		var hasPt = (typeof localX === "number" && typeof localY === "number" && isFinite(localX) && isFinite(localY));
		var ptX = hasPt ? (r0.left + localX) : (r0.left + r0.width / 2);
		var ptY = hasPt ? (r0.top + localY) : (r0.top + r0.height / 2);
		var ptInView = ptX >= 0 && ptX <= vw && ptY >= 0 && ptY <= vh;
		if (forceCenter || !ptInView) {
			if (hasPt && topWin.scrollBy) {
				topWin.scrollBy({
					left: ptX - vw / 2,
					top: ptY - vh / 2,
					behavior: "instant"
				});
			} else if (el.scrollIntoView) {
				el.scrollIntoView({ block: "center", inline: "center", behavior: "instant" });
			}
			r0 = getRect(el);
			var ptX2 = hasPt ? (r0.left + localX) : (r0.left + r0.width / 2);
			var ptY2 = hasPt ? (r0.top + localY) : (r0.top + r0.height / 2);
			if (!(ptX2 >= 0 && ptX2 <= vw && ptY2 >= 0 && ptY2 <= vh) && el.scrollIntoView) {
				el.scrollIntoView({ block: "center", inline: "center", behavior: "instant" });
				r0 = getRect(el);
			}
		}
	}
	var sx = topWin.scrollX || 0;
	var sy = topWin.scrollY || 0;
	return {
		connected: true,
		visible: true,
		left: r0.left,
		top: r0.top,
		doc_left: r0.left + sx,
		doc_top: r0.top + sy,
		width: r0.width,
		height: r0.height
	};
}` + MIMIR_CDP_SOURCE_URL_COMMENT

// Read element state for expect assertions (text, value, visible, checked, enabled, attr).
JS_READ_ELEMENT_STATE_FN :: `function(attrName) {
	var el = this;
	if (!el || !el.isConnected) return { connected: false };
	var doc = el.ownerDocument || document;
	var win = doc.defaultView || window;
	var visible = true;
	var cur = el;
	var guard = 0;
	while (cur && cur.nodeType === 1 && guard < 128) {
		guard++;
		var st = win.getComputedStyle(cur);
		if (!st || st.display === "none" || st.visibility === "hidden" ||
		    st.visibility === "collapse" || parseFloat(st.opacity) === 0) {
			visible = false;
			break;
		}
		cur = cur.parentElement || (cur.getRootNode && cur.getRootNode().host) || null;
	}
	var r = el.getBoundingClientRect();
	if (visible) visible = r.width > 0 && r.height > 0;
	var disabled = Boolean(el.disabled || el.getAttribute("aria-disabled") === "true" ||
		(el.closest && el.closest("fieldset[disabled]")));
	return {
		connected: true,
		visible: visible,
		enabled: !disabled,
		checked: Boolean(el.checked || el.getAttribute("aria-checked") === "true"),
		text: String(el.innerText || el.textContent || "").replace(/\s+/g, " ").trim(),
		value: el.value != null ? String(el.value) : "",
		attr: attrName ? (el.getAttribute(attrName) != null ? String(el.getAttribute(attrName)) : "") : "",
		hasAttr: attrName ? el.hasAttribute(attrName) : false
	};
}` + MIMIR_CDP_SOURCE_URL_COMMENT
