#+vet explicit-allocators
package css_props

// Semantic top-level CSS property groups, ordered outside-in / top-to-bottom.
Css_Prop_Group :: enum u8 {
	Custom_Properties,
	Reset_And_Content,
	Positioning,
	Layout,
	Box_Model,
	Border_And_Outline,
	Background_And_Color,
	Typography,
	Visual_And_Effects,
	Animation_And_Transitions,
	Interaction,
	Svg_And_Paged,
}

// Semantic CSS property subgroups (55 total), partitioned across the 12 top-level groups.
Css_Prop_Subgroup :: enum u8 {
	Custom_Properties,
	Reset_And_Generated_Content,
	Counters_And_Lists,
	Position_Mode,
	Anchor_Positioning,
	Insets,
	Stacking_And_Float,
	Display_And_Visibility,
	Containment_And_Containers,
	Flexbox,
	Grid,
	Masonry_And_Item_Flow,
	Alignment_And_Order,
	Multicol_And_Gap_Rules,
	Fragmentation,
	Writing_Modes_And_Ruby,
	Tables,
	Regions_And_Exclusions,
	Sizing,
	Margin,
	Padding,
	Overflow_And_Overscroll,
	Scrolling_And_Snap,
	Object_And_Resize,
	Border,
	Border_Radius_And_Corners,
	Outline,
	Box_Shadow,
	Color_System,
	Background_And_Blending,
	Font,
	Line_And_Baseline,
	Spacing_And_Alignment,
	Wrapping_And_Hyphenation,
	Text_Decoration_And_Emphasis,
	Math_And_Glyphs,
	Opacity_And_Filters,
	Clip_And_Mask,
	Shapes,
	Motion_Path,
	Transforms,
	Images_And_Appearance,
	View_Transitions,
	Transitions,
	Animations,
	Timelines_And_Triggers,
	Performance_Hints,
	Pointer_And_Cursor,
	Caret_And_Input,
	Interest_And_Navigation,
	Svg_Geometry,
	Svg_Fill_And_Stroke,
	Svg_Markers_And_Rendering,
	Paged_Media,
	Speech_And_Aural,
}

// Canonical metadata for a single standard CSS property (descending-alignment packed).
Css_Prop_Info :: struct {
	name:          string,
	default_order: u16,
	group:         Css_Prop_Group,
	subgroup:      Css_Prop_Subgroup,
}

#assert(size_of(Css_Prop_Info) == 24)

// Half-open slice range [start, end) into ALL_CSS_PROPS for a single lowercase ASCII initial letter.
Letter_Range :: struct {
	start: u16,
	end:   u16,
}

#assert(size_of(Letter_Range) == 4)

@(private = "file", rodata)
_GROUP_NAMES := [Css_Prop_Group]string{
	.Custom_Properties         = "custom-properties",
	.Reset_And_Content         = "reset-and-content",
	.Positioning               = "positioning",
	.Layout                    = "layout",
	.Box_Model                 = "box-model",
	.Border_And_Outline        = "border-and-outline",
	.Background_And_Color      = "background-and-color",
	.Typography                = "typography",
	.Visual_And_Effects        = "visual-and-effects",
	.Animation_And_Transitions = "animation-and-transitions",
	.Interaction               = "interaction",
	.Svg_And_Paged             = "svg-and-paged",
}

@(private = "file", rodata)
_SUBGROUP_NAMES := [Css_Prop_Subgroup]string{
	.Custom_Properties            = "custom-properties",
	.Reset_And_Generated_Content  = "reset-and-generated-content",
	.Counters_And_Lists           = "counters-and-lists",
	.Position_Mode                = "position-mode",
	.Anchor_Positioning           = "anchor-positioning",
	.Insets                       = "insets",
	.Stacking_And_Float           = "stacking-and-float",
	.Display_And_Visibility       = "display-and-visibility",
	.Containment_And_Containers   = "containment-and-containers",
	.Flexbox                      = "flexbox",
	.Grid                         = "grid",
	.Masonry_And_Item_Flow        = "masonry-and-item-flow",
	.Alignment_And_Order          = "alignment-and-order",
	.Multicol_And_Gap_Rules       = "multicol-and-gap-rules",
	.Fragmentation                = "fragmentation",
	.Writing_Modes_And_Ruby       = "writing-modes-and-ruby",
	.Tables                       = "tables",
	.Regions_And_Exclusions       = "regions-and-exclusions",
	.Sizing                       = "sizing",
	.Margin                       = "margin",
	.Padding                      = "padding",
	.Overflow_And_Overscroll      = "overflow-and-overscroll",
	.Scrolling_And_Snap           = "scrolling-and-snap",
	.Object_And_Resize            = "object-and-resize",
	.Border                       = "border",
	.Border_Radius_And_Corners    = "border-radius-and-corners",
	.Outline                      = "outline",
	.Box_Shadow                   = "box-shadow",
	.Color_System                 = "color-system",
	.Background_And_Blending      = "background-and-blending",
	.Font                         = "font",
	.Line_And_Baseline            = "line-and-baseline",
	.Spacing_And_Alignment        = "spacing-and-alignment",
	.Wrapping_And_Hyphenation     = "wrapping-and-hyphenation",
	.Text_Decoration_And_Emphasis = "text-decoration-and-emphasis",
	.Math_And_Glyphs              = "math-and-glyphs",
	.Opacity_And_Filters          = "opacity-and-filters",
	.Clip_And_Mask                = "clip-and-mask",
	.Shapes                       = "shapes",
	.Motion_Path                  = "motion-path",
	.Transforms                   = "transforms",
	.Images_And_Appearance        = "images-and-appearance",
	.View_Transitions             = "view-transitions",
	.Transitions                  = "transitions",
	.Animations                   = "animations",
	.Timelines_And_Triggers       = "timelines-and-triggers",
	.Performance_Hints            = "performance-hints",
	.Pointer_And_Cursor           = "pointer-and-cursor",
	.Caret_And_Input              = "caret-and-input",
	.Interest_And_Navigation      = "interest-and-navigation",
	.Svg_Geometry                 = "svg-geometry",
	.Svg_Fill_And_Stroke          = "svg-fill-and-stroke",
	.Svg_Markers_And_Rendering    = "svg-markers-and-rendering",
	.Paged_Media                  = "paged-media",
	.Speech_And_Aural             = "speech-and-aural",
}

@(private = "file", rodata)
_SUBGROUP_GROUPS := [Css_Prop_Subgroup]Css_Prop_Group{
	.Custom_Properties            = .Custom_Properties,
	.Reset_And_Generated_Content  = .Reset_And_Content,
	.Counters_And_Lists           = .Reset_And_Content,
	.Position_Mode                = .Positioning,
	.Anchor_Positioning           = .Positioning,
	.Insets                       = .Positioning,
	.Stacking_And_Float           = .Positioning,
	.Display_And_Visibility       = .Layout,
	.Containment_And_Containers   = .Layout,
	.Flexbox                      = .Layout,
	.Grid                         = .Layout,
	.Masonry_And_Item_Flow        = .Layout,
	.Alignment_And_Order          = .Layout,
	.Multicol_And_Gap_Rules       = .Layout,
	.Fragmentation                = .Layout,
	.Writing_Modes_And_Ruby       = .Layout,
	.Tables                       = .Layout,
	.Regions_And_Exclusions       = .Layout,
	.Sizing                       = .Box_Model,
	.Margin                       = .Box_Model,
	.Padding                      = .Box_Model,
	.Overflow_And_Overscroll      = .Box_Model,
	.Scrolling_And_Snap           = .Box_Model,
	.Object_And_Resize            = .Box_Model,
	.Border                       = .Border_And_Outline,
	.Border_Radius_And_Corners    = .Border_And_Outline,
	.Outline                      = .Border_And_Outline,
	.Box_Shadow                   = .Border_And_Outline,
	.Color_System                 = .Background_And_Color,
	.Background_And_Blending      = .Background_And_Color,
	.Font                         = .Typography,
	.Line_And_Baseline            = .Typography,
	.Spacing_And_Alignment        = .Typography,
	.Wrapping_And_Hyphenation     = .Typography,
	.Text_Decoration_And_Emphasis = .Typography,
	.Math_And_Glyphs              = .Typography,
	.Opacity_And_Filters          = .Visual_And_Effects,
	.Clip_And_Mask                = .Visual_And_Effects,
	.Shapes                       = .Visual_And_Effects,
	.Motion_Path                  = .Visual_And_Effects,
	.Transforms                   = .Visual_And_Effects,
	.Images_And_Appearance        = .Visual_And_Effects,
	.View_Transitions             = .Animation_And_Transitions,
	.Transitions                  = .Animation_And_Transitions,
	.Animations                   = .Animation_And_Transitions,
	.Timelines_And_Triggers       = .Animation_And_Transitions,
	.Performance_Hints            = .Animation_And_Transitions,
	.Pointer_And_Cursor           = .Interaction,
	.Caret_And_Input              = .Interaction,
	.Interest_And_Navigation      = .Interaction,
	.Svg_Geometry                 = .Svg_And_Paged,
	.Svg_Fill_And_Stroke          = .Svg_And_Paged,
	.Svg_Markers_And_Rendering    = .Svg_And_Paged,
	.Paged_Media                  = .Svg_And_Paged,
	.Speech_And_Aural             = .Svg_And_Paged,
}

// Return the canonical kebab-case name of a top-level CSS property group.
@(require_results)
group_name :: proc "contextless" (g: Css_Prop_Group) -> string {
	return _GROUP_NAMES[g]
}

// Return the canonical kebab-case name of a CSS property subgroup.
@(require_results)
subgroup_name :: proc "contextless" (sg: Css_Prop_Subgroup) -> string {
	return _SUBGROUP_NAMES[sg]
}

// Return the parent top-level group that owns `sg`.
@(require_results)
subgroup_group :: proc "contextless" (sg: Css_Prop_Subgroup) -> Css_Prop_Group {
	return _SUBGROUP_GROUPS[sg]
}
