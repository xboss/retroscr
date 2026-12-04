//! Rust owns the GPU pipeline. The native bridge passes borrowed Metal objects.
use crate::preset;
use foreign_types::ForeignTypeRef;
use metal::*;
use std::ffi::c_void;
use std::panic::{catch_unwind, AssertUnwindSafe};

const SHADER: &str = include_str!("../shaders/crt.metal");

pub struct Renderer {
    queue: CommandQueue,
    pipeline: RenderPipelineState,
}

impl Renderer {
    fn new(device: &DeviceRef) -> Result<Self, String> {
        let library = device.new_library_with_source(SHADER, &CompileOptions::new())?;
        let vertex = library.get_function("fullscreen_vertex", None)?;
        let fragment = library.get_function("crt_fragment", None)?;
        let descriptor = RenderPipelineDescriptor::new();
        descriptor.set_vertex_function(Some(&vertex));
        descriptor.set_fragment_function(Some(&fragment));
        descriptor.color_attachments().object_at(0)
            .ok_or_else(|| "Missing color attachment".to_string())?
            .set_pixel_format(MTLPixelFormat::BGRA8Unorm);
        Ok(Self {
            queue: device.new_command_queue(),
            pipeline: device.new_render_pipeline_state(&descriptor)?,
        })
    }

    /// Runs on the serial capture queue. Returns false if no drawable is available.
    /// Wait for GPU completion before the bridge releases the capture buffer.
    fn draw(&self, layer: &MetalLayerRef, source: &TextureRef,
            params: preset::Params) -> Result<bool, String> {
        let Some(drawable) = layer.next_drawable() else {
            return Ok(false);
        };
        let pass = RenderPassDescriptor::new();
        let attachment = pass.color_attachments().object_at(0)
            .ok_or_else(|| "Missing render target".to_string())?;
        attachment.set_texture(Some(drawable.texture()));
        attachment.set_load_action(MTLLoadAction::DontCare);
        attachment.set_store_action(MTLStoreAction::Store);

        let params = params.sanitized();
        let command = self.queue.new_command_buffer();
        let encoder = command.new_render_command_encoder(pass);
        encoder.set_render_pipeline_state(&self.pipeline);
        encoder.set_fragment_texture(0, Some(source));
        encoder.set_fragment_bytes(0, std::mem::size_of_val(&params) as u64,
                                   (&params as *const preset::Params).cast());
        encoder.draw_primitives(MTLPrimitiveType::Triangle, 0, 3);
        encoder.end_encoding();
        command.present_drawable(drawable);
        command.commit();
        command.wait_until_completed();
        if command.status() != MTLCommandBufferStatus::Completed {
            return Err(format!("Metal command buffer: {:?}", command.status()));
        }
        Ok(true)
    }
}

// Native code retains the device/layer/texture during each call; it owns the
// renderer pointer, and never destroys it while a render callback is running.
// Panics must not unwind across the C ABI.
#[no_mangle]
pub extern "C" fn rs_renderer_create(device: *mut c_void) -> *mut Renderer {
    if device.is_null() { return std::ptr::null_mut(); }
    match catch_unwind(AssertUnwindSafe(|| {
        let device = unsafe { DeviceRef::from_ptr(device.cast()) };
        Renderer::new(device)
    })) {
        Ok(Ok(renderer)) => Box::into_raw(Box::new(renderer)),
        Ok(Err(error)) => { eprintln!("retroscr: {error}"); std::ptr::null_mut() }
        Err(_) => { eprintln!("retroscr: renderer initialization panicked"); std::ptr::null_mut() }
    }
}

#[no_mangle]
pub extern "C" fn rs_renderer_draw(renderer: *mut Renderer, layer: *mut c_void,
                                    source: *mut c_void, params: *const preset::Params) -> i32 {
    if renderer.is_null() || layer.is_null() || source.is_null() || params.is_null() { return -1; }
    match catch_unwind(AssertUnwindSafe(|| unsafe {
        let layer = MetalLayerRef::from_ptr(layer.cast());
        let source = TextureRef::from_ptr(source.cast());
        (&*renderer).draw(layer, source, *params)
    })) {
        Ok(Ok(true)) => 1,
        Ok(Ok(false)) => 0,
        Ok(Err(error)) => { eprintln!("retroscr: {error}"); -1 }
        Err(_) => { eprintln!("retroscr: renderer panicked"); -1 }
    }
}

#[no_mangle]
pub extern "C" fn rs_renderer_destroy(renderer: *mut Renderer) {
    if !renderer.is_null() {
        let _ = catch_unwind(AssertUnwindSafe(|| unsafe { drop(Box::from_raw(renderer)); }));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn compile_pipeline_on_available_metal_device() {
        // Some hosted macOS CI virtual machines expose no Metal GPU.
        if let Some(device) = Device::system_default() {
            Renderer::new(&device).expect("MSL shader and pipeline must compile");
        } else {
            eprintln!("No Metal device; skipping GPU pipeline test");
        }
    }
}
