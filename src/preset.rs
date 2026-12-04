/// Keep the layout identical to `Params` in shaders/crt.metal (8 floats).
#[repr(C)]
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Params {
    pub scanline: f32,
    pub mask: f32,
    pub curvature: f32,
    pub vignette: f32,
    pub period: f32,
    pub gain: f32,
    pub _pad: [f32; 2],
}

/// IDs are shared with the small AppKit menu in native/bridge.m.
/// 0 = Soft CRT, 1 = Classic CRT, 2 = Scanlines, 3 = Curved CRT,
/// 4 = Passthrough (useful for checking pixel alignment).
pub fn params(preset: u32, backing_scale: f32) -> Params {
    let period = if backing_scale >= 1.5 { 4.0 } else { 3.0 };
    let (scanline, mask, curvature, vignette, gain) = match preset {
        1 => (0.30, 0.14, 0.0, 0.10, 1.12),
        2 => (0.24, 0.0, 0.0, 0.0, 1.05),
        3 => (0.30, 0.14, 0.055, 0.19, 1.12),
        4 => (0.0, 0.0, 0.0, 0.0, 1.0),
        _ => (0.12, 0.045, 0.0, 0.025, 1.04),
    };
    Params { scanline, mask, curvature, vignette, period, gain, _pad: [0.0; 2] }
}

/// The settings panel uses the same ranges. Non-finite values are rejected
/// even if the preferences file was edited manually.
impl Params {
    pub fn sanitized(self) -> Self {
        let defaults = params(0, 2.0);
        fn bound(value: f32, min: f32, max: f32, fallback: f32) -> f32 {
            if value.is_finite() { value.clamp(min, max) } else { fallback }
        }
        Self {
            scanline: bound(self.scanline, 0.0, 1.0, defaults.scanline),
            mask: bound(self.mask, 0.0, 1.0, defaults.mask),
            curvature: bound(self.curvature, 0.0, 0.25, defaults.curvature),
            vignette: bound(self.vignette, 0.0, 1.0, defaults.vignette),
            period: bound(self.period, 2.0, 12.0, defaults.period),
            gain: bound(self.gain, 0.5, 2.0, defaults.gain),
            _pad: [0.0; 2],
        }
    }
}

// Keep these signatures in sync with native/bridge.h. The settings panel
// obtains all built-in defaults from Rust instead of duplicating presets.
#[cfg(target_os = "macos")]
#[no_mangle]
pub extern "C" fn rs_preset_params(preset: u32, backing_scale: f32) -> Params {
    params(preset, backing_scale)
}

#[cfg(target_os = "macos")]
#[no_mangle]
pub extern "C" fn rs_sanitize_params(value: Params) -> Params {
    value.sanitized()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shader_uniform_layout() {
        assert_eq!(std::mem::size_of::<Params>(), 32);
        assert_eq!(std::mem::align_of::<Params>(), 4);
        assert_eq!(std::mem::offset_of!(Params, scanline), 0);
        assert_eq!(std::mem::offset_of!(Params, mask), 4);
        assert_eq!(std::mem::offset_of!(Params, curvature), 8);
        assert_eq!(std::mem::offset_of!(Params, vignette), 12);
        assert_eq!(std::mem::offset_of!(Params, period), 16);
        assert_eq!(std::mem::offset_of!(Params, gain), 20);
        assert_eq!(std::mem::offset_of!(Params, _pad), 24);
    }

    #[test]
    fn default_preserves_geometry() {
        let p = params(0, 2.0);
        assert_eq!(p.curvature, 0.0);
        assert!(p.scanline > 0.0);
        assert_eq!(p.period, 4.0);
        assert_eq!(params(0, 1.0).period, 3.0);
        assert_eq!(params(999, 2.0), p);
    }

    #[test]
    fn valid_presets_survive_validation() {
        for scale in [1.0, 2.0] {
            for id in 0..5 {
                let p = params(id, scale);
                assert_eq!(p.sanitized(), p);
            }
        }
    }

    #[test]
    fn custom_settings_are_validated() {
        let p = Params {
            scanline: -0.5,
            mask: 1.5,
            curvature: f32::NAN,
            vignette: 0.4,
            period: 0.0,
            gain: f32::INFINITY,
            _pad: [9.0; 2],
        }.sanitized();
        assert_eq!(p.scanline, 0.0);
        assert_eq!(p.mask, 1.0);
        assert_eq!(p.curvature, 0.0);
        assert_eq!(p.vignette, 0.4);
        assert_eq!(p.period, 2.0);
        assert_eq!(p.gain, params(0, 2.0).gain);
        assert_eq!(p._pad, [0.0; 2]);
    }

    #[test]
    fn passthrough_is_identity() {
        let p = params(4, 2.0);
        assert_eq!([p.scanline, p.mask, p.curvature, p.vignette], [0.0; 4]);
        assert_eq!(p.gain, 1.0);
    }
}
