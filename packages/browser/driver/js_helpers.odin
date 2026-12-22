#+vet explicit-allocators
package browser_driver

// Anonymous JS IIFEs executed via Runtime.evaluate / Runtime.callFunctionOn.
// All dynamic locator parameters are passed strictly as JSON values (zero JS string injection).

// Query all matching elements for a parsed locator chain, piercing open Shadow DOM.
// Invoked as: (<JS_LOCATOR_RESOLVE_FN>)(<locator_json>, <return_element_bool>)
// When return_element == false: returns JSON summary { count, candidates: [...] }.
// When return_element == true: returns the single matched DOM Element (or null if count != 1).
JS_LOCATOR_RESOLVE_FN :: `(function(spec, returnEl) {
	function norm(s) {
		return String(s == null ? "" : s).replace(/\s+/g, " ").trim();
	}
	function collectAll(root, out) {
		if (!root) return;
		var stack = [root];
		while (stack.length > 0) {
			var cur = stack.pop();
			var children = cur.children || [];
			for (var i = children.length - 1; i >= 0; i--) {
				var el = children[i];
				if (el.shadowRoot) stack.push(el.shadowRoot);
				stack.push(el);
			}
			if (cur !== root && cur.nodeType === 1) {
				out.push(cur);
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
			if (t === "button" || t === "submit" || t === "reset") return "button";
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
	function isLabelableControl(el) {
		var tag = (el.tagName || "").toLowerCase();
		return tag === "input" || tag === "textarea" || tag === "select" || tag === "button" ||
			tag === "meter" || tag === "output" || tag === "progress" || Boolean(el.isContentEditable);
	}
	function labelTextFor(el) {
		if (!isLabelableControl(el)) return "";
		if (el.labels && el.labels.length > 0) {
			var parts = [];
			for (var i = 0; i < el.labels.length; i++) {
				var t = norm(el.labels[i].innerText || el.labels[i].textContent);
				if (t) parts.push(t);
			}
			if (parts.length > 0) return parts.join(" ");
		}
		if (el.id) {
			var root = el.getRootNode ? el.getRootNode() : document;
			if (root && root.querySelector) {
				var lbl = root.querySelector('label[for="' + CSS.escape(el.id) + '"]');
				if (lbl) return norm(lbl.innerText || lbl.textContent);
			}
		}
		var parent = el.parentElement && el.parentElement.closest && el.parentElement.closest("label");
		if (parent) return norm(parent.innerText || parent.textContent);
		return "";
	}
	function accessibleName(el) {
		var ariaLabel = el.getAttribute && el.getAttribute("aria-label");
		if (ariaLabel) return norm(ariaLabel);
		var labelledBy = el.getAttribute && el.getAttribute("aria-labelledby");
		if (labelledBy) {
			var root = el.getRootNode ? el.getRootNode() : document;
			var ids = labelledBy.trim().split(/\s+/);
			var parts = [];
			for (var i = 0; i < ids.length; i++) {
				var ref = root.getElementById ? root.getElementById(ids[i]) : document.getElementById(ids[i]);
				if (ref) parts.push(norm(ref.innerText || ref.textContent));
			}
			if (parts.length > 0) return parts.join(" ");
		}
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
		}
		if (tag === "textarea" && ph) return norm(ph);
		var txt = norm(el.innerText || el.textContent);
		if (txt) return txt;
		var title = el.getAttribute && el.getAttribute("title");
		if (title) return norm(title);
		return "";
	}
	function matchName(actual, expected, exact, substr) {
		var a = norm(actual);
		var e = norm(expected);
		if (substr) return a.toLowerCase().indexOf(e.toLowerCase()) >= 0;
		if (exact) return a === e;
		return a.toLowerCase() === e.toLowerCase();
	}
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
			var pool = [];
			if (seg.kind === "css") {
				var qRoots = [root];
				if (root.shadowRoot) qRoots.push(root.shadowRoot);
				var allEls = [];
				collectAll(root, allEls);
				for (var j = 0; j < allEls.length; j++) {
					if (allEls[j].shadowRoot) qRoots.push(allEls[j].shadowRoot);
				}
				for (var q = 0; q < qRoots.length; q++) {
					try {
						var found = qRoots[q].querySelectorAll(seg.value);
						for (var k = 0; k < found.length; k++) {
							if (!seen.has(found[k])) {
								seen.add(found[k]);
								out.push(found[k]);
							}
						}
					} catch (e) {}
				}
				continue;
			}
			if (root.shadowRoot) collectAll(root.shadowRoot, pool);
			collectAll(root, pool);
			for (var i = 0; i < pool.length; i++) {
				var el = pool[i];
				if (seen.has(el)) continue;
				var ok = false;
				if (seg.kind === "testid") {
					ok = el.getAttribute && el.getAttribute("data-testid") === seg.value;
				} else if (seg.kind === "placeholder") {
					var p = el.getAttribute && el.getAttribute("placeholder");
					ok = p != null && matchName(p, seg.value, seg.exact, !seg.exact);
				} else if (seg.kind === "label") {
					var lt = labelTextFor(el);
					ok = lt.length > 0 && matchName(lt, seg.value, seg.exact, !seg.exact);
				} else if (seg.kind === "text") {
					var elTxt = norm(el.innerText || el.textContent);
					if (elTxt.length > 0 && matchName(elTxt, seg.value, seg.exact, !seg.exact)) {
						// Prefer deepest matching element (exclude ancestor if a child also matches).
						var childMatches = false;
						for (var c = 0; c < el.children.length; c++) {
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
							var dis = Boolean(el.disabled || el.getAttribute("aria-disabled") === "true");
							ok = dis === seg.disabled;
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
		if (current.length === 0) break;
	}
	if (returnEl) {
		return current.length === 1 ? current[0] : null;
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
// Invoked via Runtime.callFunctionOn(objectId, JS_CHECK_ACTIONABLE_FN, awaitPromise: true, returnByValue: true).
JS_CHECK_ACTIONABLE_FN :: `async function(needScroll, needStable) {
	var el = this;
	if (!el || !el.isConnected) {
		return { connected: false };
	}
	function isVisibleNow(node) {
		var style = window.getComputedStyle(node);
		if (!style || style.display === "none" || style.visibility === "hidden" || parseFloat(style.opacity) === 0) {
			return false;
		}
		var r = node.getBoundingClientRect();
		return r.width > 0 && r.height > 0;
	}
	if (!isVisibleNow(el)) {
		return { connected: true, visible: false };
	}
	if (needScroll) {
		var r0 = el.getBoundingClientRect();
		var inView = r0.top >= 0 && r0.left >= 0 && r0.bottom <= window.innerHeight && r0.right <= window.innerWidth;
		if (!inView && el.scrollIntoView) {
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
	var r1 = el.getBoundingClientRect();
	if (needStable) {
		await nextFrame();
		var r2 = el.getBoundingClientRect();
		await nextFrame();
		var r3 = el.getBoundingClientRect();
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
	var editable = !disabled && (
		el.isContentEditable ||
		tag === "textarea" ||
		tag === "select" ||
		(tag === "input" && !el.readOnly)
	);
	var cx = r1.left + r1.width / 2;
	var cy = r1.top + r1.height / 2;
	return {
		connected: true,
		visible: true,
		stable: stable,
		enabled: !disabled,
		editable: editable,
		x: cx,
		y: cy,
		left: r1.left,
		top: r1.top,
		width: r1.width,
		height: r1.height,
		tag: tag,
		checked: Boolean(el.checked || el.getAttribute("aria-checked") === "true"),
		value: el.value != null ? String(el.value) : "",
		text: String(el.innerText || el.textContent || "").trim()
	};
}`

// Hit-test verification: checks whether `hitNode` (from DOM.getNodeForLocation with
// includeUserAgentShadowDOM: true) is the target element, inside it, or inside its shadow tree.
JS_HIT_NODE_MATCHES_FN :: `function(hitNode) {
	var target = this;
	if (!target || !hitNode) return false;
	var cur = hitNode;
	var guard = 0;
	while (cur && guard < 128) {
		guard++;
		if (cur === target) return true;
		if (target.contains && target.contains(cur)) return true;
		if (cur.parentNode) {
			cur = cur.parentNode;
		} else if (cur.host) {
			cur = cur.host;
		} else {
			break;
		}
	}
	return false;
}`

// Focus element and clear editable value prior to Input.insertText.
JS_FOCUS_AND_CLEAR_FN :: `function(clearVal) {
	var el = this;
	if (el.focus) el.focus();
	if (clearVal) {
		var tag = (el.tagName || "").toLowerCase();
		if (tag === "input" || tag === "textarea") {
			el.value = "";
			el.dispatchEvent(new Event("input", { bubbles: true }));
		} else if (el.isContentEditable) {
			el.textContent = "";
			el.dispatchEvent(new Event("input", { bubbles: true }));
		}
	}
	return true;
}`

// Select an option on a <select> element by value or visible label.
JS_SELECT_OPTION_FN :: `function(targetVal) {
	var el = this;
	if (!el || (el.tagName || "").toLowerCase() !== "select") return false;
	var found = false;
	for (var i = 0; i < el.options.length; i++) {
		var opt = el.options[i];
		if (opt.value === targetVal || opt.text.trim() === targetVal) {
			el.selectedIndex = i;
			found = true;
			break;
		}
	}
	if (found) {
		el.dispatchEvent(new Event("input", { bubbles: true }));
		el.dispatchEvent(new Event("change", { bubbles: true }));
	}
	return found;
}`

// Read element state for expect assertions (text, value, visible, checked, enabled, attr).
JS_READ_ELEMENT_STATE_FN :: `function(attrName) {
	var el = this;
	if (!el || !el.isConnected) return { connected: false };
	var style = window.getComputedStyle(el);
	var r = el.getBoundingClientRect();
	var visible = Boolean(style && style.display !== "none" && style.visibility !== "hidden" &&
		parseFloat(style.opacity) > 0 && r.width > 0 && r.height > 0);
	var disabled = Boolean(el.disabled || el.getAttribute("aria-disabled") === "true");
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
}`
