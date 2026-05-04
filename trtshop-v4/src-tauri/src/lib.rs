use tauri::{Manager, WebviewUrl, WebviewWindowBuilder};

/// Open a hidden webview, inject @page CSS for the target printer,
/// call window.print(), and close the webview automatically.
///
/// printer_type: "thermal"  → 80 mm roll, 2 mm margin, Courier 11 px
///               anything   → A4 portrait, 12 mm margin, Arial 11 pt
#[tauri::command]
async fn print_document(
    app: tauri::AppHandle,
    html: String,
    printer_type: String,
) -> Result<(), String> {
    let page_css = if printer_type == "thermal" {
        "@page{size:80mm auto;margin:2mm}body{margin:0;font-family:'Courier New',monospace;font-size:11px}"
    } else {
        "@page{size:A4 portrait;margin:12mm}body{margin:0;font-family:Arial,sans-serif;font-size:11pt}"
    };

    // Write a self-contained HTML file to the OS temp directory.
    // This avoids data: URI length limits for large receipts.
    let tmp_dir  = std::env::temp_dir();
    let tmp_name = format!("trt_print_{}.html", timestamp_ms());
    let tmp_path = tmp_dir.join(&tmp_name);

    let full_html = format!(
        "<!doctype html><html><head><meta charset='utf-8'>\
<style>{css}</style></head><body>\
{body}\
<script>\
window.addEventListener('load',function(){{\
  // Give it a tiny delay to render then print
  setTimeout(function(){{ window.print(); }}, 500);\
  // Instead of auto-closing which causes hangs if the print dialog is open,
  // we let the user close it, or we rely on the afterprint event.
  window.addEventListener('afterprint', function() {{ window.close(); }});\
}});\
</script>\
</body></html>",
        css  = page_css,
        body = html,
    );

    std::fs::write(&tmp_path, &full_html)
        .map_err(|e| format!("Failed to write print temp file: {e}"))?;

    // Build a file:// URL from the temp path
    let file_url = format!(
        "file:///{}",
        tmp_path
            .to_string_lossy()
            .replace('\\', "/")   // Windows path separators
    );

    let url = WebviewUrl::External(
        file_url.parse().map_err(|e| format!("Bad URL: {e}"))?,
    );

    let label = format!("print-{}", timestamp_ms());

    WebviewWindowBuilder::new(&app, &label, url)
        .title("TRT Print Details")
        .inner_size(400.0, 500.0)
        .visible(true)
        .build()
        .map_err(|e| format!("Failed to open print window: {e}"))?;

    // Schedule temp file cleanup after the window has had time to print.
    // We spawn a thread so we don't block the command handler.
    std::thread::spawn(move || {
        std::thread::sleep(std::time::Duration::from_secs(30));
        let _ = std::fs::remove_file(&tmp_path);
    });

    Ok(())
}

fn timestamp_ms() -> u128 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
}

#[cfg(target_os = "windows")]
mod win_printer {
    use std::ptr;
    use windows::{
        core::PWSTR,
        core::PCWSTR,
        Win32::Graphics::Printing::{
            OpenPrinterW, ClosePrinter, StartDocPrinterW, EndDocPrinter,
            StartPagePrinter, EndPagePrinter, WritePrinter, DOC_INFO_1W,
            GetDefaultPrinterW, PRINTER_HANDLE,
        },
    };

    fn open_printer(printer_name_opt: Option<String>) -> Result<(PRINTER_HANDLE, Vec<u16>, Vec<u16>), String> {
        unsafe {
            let mut buf: Vec<u16>;
            let wide_explicit: Vec<u16>;
            let printer_name: PCWSTR;

            if let Some(name) = printer_name_opt.filter(|n| !n.is_empty()) {
                wide_explicit = name.encode_utf16().chain(std::iter::once(0)).collect();
                printer_name = PCWSTR(wide_explicit.as_ptr());
            } else {
                wide_explicit = Vec::new();
                let mut sz: u32 = 0;
                let _ = GetDefaultPrinterW(None, &mut sz);
                if sz == 0 { return Err("No default printer found".to_string()); }
                buf = vec![0; sz as usize];
                if GetDefaultPrinterW(Some(PWSTR(buf.as_mut_ptr())), &mut sz).0 == 0 {
                    return Err("Failed to get default printer name".to_string());
                }
                printer_name = PCWSTR(buf.as_ptr());
            }

            let mut h: PRINTER_HANDLE = PRINTER_HANDLE::default();
            if OpenPrinterW(printer_name, &mut h, None).is_err() {
                return Err("Failed to open printer".to_string());
            }
            Ok((h, wide_explicit, Vec::new()))
        }
    }

    pub fn send_bytes(bytes: &[u8], printer_name_opt: Option<String>) -> Result<(), String> {
        unsafe {
            let (h_printer, _w1, _w2) = open_printer(printer_name_opt)?;

            let mut doc_name = "TRT ShopOS Receipt\0".encode_utf16().collect::<Vec<u16>>();
            let mut datatype  = "RAW\0".encode_utf16().collect::<Vec<u16>>();
            let doc_info = DOC_INFO_1W {
                pDocName:    PWSTR(doc_name.as_mut_ptr()),
                pOutputFile: PWSTR(ptr::null_mut()),
                pDatatype:   PWSTR(datatype.as_mut_ptr()),
            };

            if StartDocPrinterW(h_printer, 1, &doc_info as *const DOC_INFO_1W as *const _) == 0 {
                let _ = ClosePrinter(h_printer);
                return Err("Failed to start print document".to_string());
            }
            if StartPagePrinter(h_printer).0 == 0 {
                let _ = EndDocPrinter(h_printer);
                let _ = ClosePrinter(h_printer);
                return Err("Failed to start print page".to_string());
            }

            let mut written: u32 = 0;
            let ok = WritePrinter(
                h_printer,
                bytes.as_ptr() as *const std::ffi::c_void,
                bytes.len() as u32,
                &mut written,
            );

            let _ = EndPagePrinter(h_printer);
            let _ = EndDocPrinter(h_printer);
            let _ = ClosePrinter(h_printer);

            if !ok.as_bool() { return Err("WritePrinter failed".to_string()); }
        }
        Ok(())
    }

    pub fn print_raw_text(text: &str, printer_name_opt: Option<String>) -> Result<(), String> {
        send_bytes(text.as_bytes(), printer_name_opt)
    }
}

#[tauri::command]
async fn print_raw(text: String, printer_name: Option<String>) -> Result<(), String> {
    #[cfg(target_os = "windows")]
    { win_printer::print_raw_text(&text, printer_name) }
    #[cfg(not(target_os = "windows"))]
    { Err("Raw printing is only supported on Windows".to_string()) }
}

/// Accept raw bytes from JS (logo bitmap + ESC/POS text combined).
/// JS passes a number array: invoke('print_raw_bytes', { bytes: [...uint8array] })
#[tauri::command]
async fn print_raw_bytes(bytes: Vec<u8>, printer_name: Option<String>) -> Result<(), String> {
    #[cfg(target_os = "windows")]
    { win_printer::send_bytes(&bytes, printer_name) }
    #[cfg(not(target_os = "windows"))]
    { Err("Raw printing is only supported on Windows".to_string()) }
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    tauri::Builder::default()
        .plugin(tauri_plugin_shell::init())
        .invoke_handler(tauri::generate_handler![print_document, print_raw, print_raw_bytes])
        .setup(|app| {
            let win = app.get_webview_window("main")
                .ok_or("main window not found")?;
            win.maximize()?;
            Ok(())
        })
        .run(tauri::generate_context!())
        .expect("error while running TRT ShopOS");
}
