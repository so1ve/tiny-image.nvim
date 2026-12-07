use std::env;
use std::fs;
use std::io::Cursor;
use std::path::Path;
use std::process;

use image::imageops::FilterType;
use image::{ImageFormat, ImageReader, Rgba, RgbaImage};
use resvg::{tiny_skia, usvg};

const VERSION: &str = env!("CARGO_PKG_VERSION");

struct Decoded {
    image: RgbaImage,
    format: &'static str,
}

fn fit_dimensions(w: u32, h: u32, max_w: u32, max_h: u32) -> (u32, u32) {
    if w == 0 || h == 0 {
        return (1, 1);
    }
    if (max_w == 0 || w <= max_w) && (max_h == 0 || h <= max_h) {
        return (w, h);
    }

    let mut scale = 1.0_f64;
    if max_w > 0 && w > max_w {
        scale = scale.min(f64::from(max_w) / f64::from(w));
    }
    if max_h > 0 && h > max_h {
        scale = scale.min(f64::from(max_h) / f64::from(h));
    }

    let dst_w = ((f64::from(w) * scale).round() as u32).max(1);
    let dst_h = ((f64::from(h) * scale).round() as u32).max(1);
    (dst_w, dst_h)
}

fn is_svg(path: &Path, data: &[u8]) -> bool {
    if path
        .extension()
        .and_then(|e| e.to_str())
        .is_some_and(|e| e.eq_ignore_ascii_case("svg"))
    {
        return true;
    }
    let scan_len = data.len().min(1024);
    if let Ok(head) = std::str::from_utf8(&data[..scan_len]) {
        return head.to_ascii_lowercase().contains("<svg");
    }
    false
}

fn format_name(fmt: Option<ImageFormat>) -> &'static str {
    match fmt {
        Some(ImageFormat::Png) => "png",
        Some(ImageFormat::Jpeg) => "jpeg",
        Some(ImageFormat::Gif) => "gif",
        Some(ImageFormat::WebP) => "webp",
        Some(ImageFormat::Pnm) => "pnm",
        Some(ImageFormat::Tiff) => "tiff",
        Some(ImageFormat::Tga) => "tga",
        Some(ImageFormat::Bmp) => "bmp",
        Some(ImageFormat::Ico) => "ico",
        Some(ImageFormat::Hdr) => "hdr",
        Some(ImageFormat::OpenExr) => "exr",
        Some(ImageFormat::Farbfeld) => "ff",
        Some(ImageFormat::Qoi) => "qoi",
        _ => "image",
    }
}

fn decode_svg(data: &[u8], max_w: u32, max_h: u32) -> Result<Decoded, String> {
    let mut opt = usvg::Options::default();
    opt.fontdb_mut().load_system_fonts();

    let tree =
        usvg::Tree::from_data(data, &opt).map_err(|e| format!("failed to parse SVG: {e}"))?;
    let size = tree.size();
    let orig_w = size.width().max(1.0);
    let orig_h = size.height().max(1.0);

    let mut scale = 2.0_f32;
    if max_w > 0 && orig_w * scale > max_w as f32 {
        scale = scale.min(max_w as f32 / orig_w);
    }
    if max_h > 0 && orig_h * scale > max_h as f32 {
        scale = scale.min(max_h as f32 / orig_h);
    }
    if scale <= 0.0 {
        scale = 1.0;
    }

    let w = (orig_w * scale).ceil().max(1.0) as u32;
    let h = (orig_h * scale).ceil().max(1.0) as u32;

    let mut pixmap = tiny_skia::Pixmap::new(w, h)
        .ok_or_else(|| format!("failed to allocate SVG pixmap ({w}x{h})"))?;
    let transform = tiny_skia::Transform::from_scale(scale, scale);
    resvg::render(&tree, transform, &mut pixmap.as_mut());

    // Convert premultiplied RGBA from tiny-skia back to straight RGBA for `image`.
    let mut straight = vec![0u8; (w * h * 4) as usize];
    for (src, dst) in pixmap
        .data()
        .as_chunks::<4>()
        .0
        .iter()
        .zip(straight.as_chunks_mut::<4>().0.iter_mut())
    {
        let a = src[3];
        if a == 0 {
            dst.fill(0);
        } else if a == 255 {
            dst.copy_from_slice(src);
        } else {
            let af = f32::from(a) / 255.0;
            dst[0] = (f32::from(src[0]) / af).round().clamp(0.0, 255.0) as u8;
            dst[1] = (f32::from(src[1]) / af).round().clamp(0.0, 255.0) as u8;
            dst[2] = (f32::from(src[2]) / af).round().clamp(0.0, 255.0) as u8;
            dst[3] = a;
        }
    }

    let img = RgbaImage::from_raw(w, h, straight)
        .ok_or_else(|| "failed to build RGBA image from SVG pixmap".to_string())?;
    Ok(Decoded {
        image: img,
        format: "svg",
    })
}

fn decode_bytes(path: &Path, data: &[u8], max_w: u32, max_h: u32) -> Result<Decoded, String> {
    if is_svg(path, data) {
        return decode_svg(data, max_w, max_h);
    }

    let reader = ImageReader::new(Cursor::new(data))
        .with_guessed_format()
        .map_err(|e| format!("failed to read image format: {e}"))?;
    let fmt = format_name(reader.format());
    let dyn_img = reader
        .decode()
        .map_err(|e| format!("failed to decode {fmt}: {e}"))?;
    Ok(Decoded {
        image: dyn_img.to_rgba8(),
        format: fmt,
    })
}

fn resize_if_needed(img: RgbaImage, max_w: u32, max_h: u32) -> RgbaImage {
    let (w, h) = img.dimensions();
    let (dst_w, dst_h) = fit_dimensions(w, h, max_w, max_h);
    if dst_w == w && dst_h == h {
        return img;
    }
    image::imageops::resize(&img, dst_w, dst_h, FilterType::CatmullRom)
}

struct DiffOutput {
    image: RgbaImage,
    diff_pixels: u64,
    total_pixels: u64,
}

fn compute_diff(left: &RgbaImage, right: &RgbaImage) -> DiffOutput {
    let (lw, lh) = left.dimensions();
    let (rw, rh) = right.dimensions();
    let w = lw.max(rw);
    let h = lh.max(rh);
    let mut out = RgbaImage::new(w, h);
    let mut diff_pixels: u64 = 0;

    for y in 0..h {
        for x in 0..w {
            let in_left = x < lw && y < lh;
            let in_right = x < rw && y < rh;
            if !in_left || !in_right {
                diff_pixels += 1;
                out.put_pixel(x, y, Rgba([255, 180, 84, 255]));
                continue;
            }

            let lp = left.get_pixel(x, y).0;
            let rp = right.get_pixel(x, y).0;
            if lp == rp {
                let luma =
                    (u32::from(rp[0]) * 77 + u32::from(rp[1]) * 150 + u32::from(rp[2]) * 29) >> 8;
                let dimmed = ((luma * 3) / 10) as u8;
                out.put_pixel(x, y, Rgba([dimmed, dimmed, dimmed, rp[3]]));
            } else {
                diff_pixels += 1;
                out.put_pixel(x, y, Rgba([255, 42, 109, 255]));
            }
        }
    }

    DiffOutput {
        image: out,
        diff_pixels,
        total_pixels: u64::from(w) * u64::from(h),
    }
}

fn parse_size_flags(args: &[String]) -> Result<(u32, u32), String> {
    let mut max_w: u32 = 1920;
    let mut max_h: u32 = 1080;
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--max-width" => {
                i += 1;
                let val = args.get(i).ok_or("--max-width requires a value")?;
                max_w = val
                    .parse()
                    .map_err(|_| format!("invalid --max-width: {val}"))?;
            }
            "--max-height" => {
                i += 1;
                let val = args.get(i).ok_or("--max-height requires a value")?;
                max_h = val
                    .parse()
                    .map_err(|_| format!("invalid --max-height: {val}"))?;
            }
            other => return Err(format!("unknown option: {other}")),
        }
        i += 1;
    }
    Ok((max_w, max_h))
}

fn run_convert(args: &[String]) -> Result<(), String> {
    if args.len() < 2 {
        return Err(
            "usage: tiny-image-cli convert <input> <output.png> [--max-width W] [--max-height H]"
                .into(),
        );
    }
    let input = Path::new(&args[0]);
    let output = Path::new(&args[1]);
    let (max_w, max_h) = parse_size_flags(&args[2..])?;

    let data = fs::read(input).map_err(|e| format!("failed to read {}: {e}", input.display()))?;
    let decoded = decode_bytes(input, &data, max_w, max_h)?;
    let (orig_w, orig_h) = decoded.image.dimensions();
    let final_img = resize_if_needed(decoded.image, max_w, max_h);
    let (w, h) = final_img.dimensions();

    final_img
        .save_with_format(output, ImageFormat::Png)
        .map_err(|e| format!("failed to write {}: {e}", output.display()))?;

    println!(
        "{{\"width\":{w},\"height\":{h},\"orig_width\":{orig_w},\"orig_height\":{orig_h},\"format\":\"{}\"}}",
        decoded.format
    );
    Ok(())
}

fn run_diff(args: &[String]) -> Result<(), String> {
    if args.len() < 3 {
        return Err(
            "usage: tiny-image-cli diff <left> <right> <output.png> [--max-width W] [--max-height H]".into(),
        );
    }
    let left_path = Path::new(&args[0]);
    let right_path = Path::new(&args[1]);
    let output = Path::new(&args[2]);
    let (max_w, max_h) = parse_size_flags(&args[3..])?;

    let left_bytes =
        fs::read(left_path).map_err(|e| format!("failed to read {}: {e}", left_path.display()))?;
    let right_bytes = fs::read(right_path)
        .map_err(|e| format!("failed to read {}: {e}", right_path.display()))?;

    let left = decode_bytes(left_path, &left_bytes, max_w, max_h)?;
    let right = decode_bytes(right_path, &right_bytes, max_w, max_h)?;
    let (lw, lh) = left.image.dimensions();
    let (rw, rh) = right.image.dimensions();

    let diff = compute_diff(&left.image, &right.image);
    let final_img = resize_if_needed(diff.image, max_w, max_h);
    let (w, h) = final_img.dimensions();

    final_img
        .save_with_format(output, ImageFormat::Png)
        .map_err(|e| format!("failed to write {}: {e}", output.display()))?;

    println!(
        "{{\"width\":{w},\"height\":{h},\"diff_pixels\":{},\"total_pixels\":{},\"left_width\":{lw},\"left_height\":{lh},\"right_width\":{rw},\"right_height\":{rh}}}",
        diff.diff_pixels, diff.total_pixels
    );
    Ok(())
}

fn print_usage() {
    println!(
        "tiny-image-cli - fast image decoder, SVG rasterizer, and pixel diff helper for tiny-image.nvim\n\
         \n\
         Commands:\n\
           convert <input> <output.png> [--max-width W] [--max-height H]\n\
           diff <left> <right> <output.png> [--max-width W] [--max-height H]\n\
           version"
    );
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    let Some(cmd) = args.first().map(String::as_str) else {
        print_usage();
        process::exit(1);
    };

    let result = match cmd {
        "version" | "--version" | "-V" => {
            println!("{VERSION}");
            Ok(())
        }
        "help" | "--help" | "-h" => {
            print_usage();
            Ok(())
        }
        "convert" => run_convert(&args[1..]),
        "diff" => run_diff(&args[1..]),
        other => Err(format!("unknown command: {other}")),
    };

    if let Err(err) = result {
        eprintln!("tiny-image-cli: {err}");
        process::exit(1);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fit_dimensions_preserves_small_and_scales_large() {
        assert_eq!(fit_dimensions(640, 480, 1920, 1080), (640, 480));
        assert_eq!(fit_dimensions(3840, 1920, 1920, 1080), (1920, 960));
        assert_eq!(fit_dimensions(1080, 2160, 1920, 1080), (540, 1080));
    }

    #[test]
    fn resvg_renders_svg() {
        let svg = br##"<svg xmlns="http://www.w3.org/2000/svg" width="32" height="16"><rect width="32" height="16" fill="#ff0000"/></svg>"##;
        let decoded = decode_bytes(Path::new("test.svg"), svg, 256, 256).expect("svg decode");
        assert_eq!(decoded.format, "svg");
        assert_eq!(decoded.image.dimensions(), (64, 32));
        assert_eq!(decoded.image.get_pixel(32, 16).0, [255, 0, 0, 255]);
    }

    #[test]
    fn compute_diff_counts_changes() {
        let mut left = RgbaImage::new(2, 1);
        let mut right = RgbaImage::new(2, 1);
        left.put_pixel(0, 0, Rgba([10, 20, 30, 255]));
        left.put_pixel(1, 0, Rgba([10, 20, 30, 255]));
        right.put_pixel(0, 0, Rgba([10, 20, 30, 255]));
        right.put_pixel(1, 0, Rgba([99, 20, 30, 255]));

        let diff = compute_diff(&left, &right);
        assert_eq!(diff.diff_pixels, 1);
        assert_eq!(diff.total_pixels, 2);
        assert_eq!(diff.image.get_pixel(1, 0).0, [255, 42, 109, 255]);
    }
}
