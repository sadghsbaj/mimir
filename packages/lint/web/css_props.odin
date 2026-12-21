#+vet explicit-allocators
package lint_web

import css_props "mimir_css:props"

// Read-only SSOT table views forwarded from mimir_css:props (zero duplication).
KNOWN_CSS_PROPERTIES := css_props.KNOWN_CSS_PROPERTIES[:]
KNOWN_CSS_DESCRIPTORS := css_props.KNOWN_CSS_DESCRIPTORS[:]

// Return true iff `name` is a known standard CSS property (ASCII case-insensitive).
@(require_results)
is_known_css_property :: proc "contextless" (name: string) -> bool {
	return css_props.is_known_css_property(name)
}

// Return true iff `name` is a known standard CSS at-rule descriptor (ASCII case-insensitive).
@(require_results)
is_known_css_descriptor :: proc "contextless" (name: string) -> bool {
	return css_props.is_known_css_descriptor(name)
}

// Return true iff `name` starts with a standard CSS vendor prefix (ASCII case-insensitive).
@(require_results)
is_vendor_prefixed_css_name :: proc "contextless" (name: string) -> bool {
	return css_props.is_vendor_prefixed_css_name(name)
}
