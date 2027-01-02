//! A strip at the lower edge of the window with a line for each file that can
//! be sent to another qube or has come from one, and for a link that was not
//! opened in one. It lies on top of the
//! browser's window and does not change that one's size, which pages can see.
//! The server's font has one size; where the browser draws twice as large, the
//! strip is drawn aside and every pixel of it put on the window as four.

use crate::wm::Res;
use std::path::PathBuf;
use x11rb::protocol::xproto::*;
use x11rb::rust_connection::RustConnection;
use x11rb::connection::Connection as _;
use x11rb::{COPY_DEPTH_FROM_PARENT, COPY_FROM_PARENT};

pub const LINE: u16 = 26;
/// the newest; the others come up when these are closed
const LINES: usize = 4;
/// the server's built-in font "fixed"
const CHAR: u16 = 6;
const SEND: &[u8] = b"Send to qube...";
const CLOSE: &[u8] = b"Close";
const PAD: u16 = 10;
/// of the screen, see start_x
const DEPTH: u8 = 24;

pub struct Line {
    pub id: u32,
    pub text: String,
    /// what the button sends; None: there is no button
    pub send: Option<PathBuf>,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Click {
    Send(u32),
    Close(u32),
}

pub struct Panel {
    pub win: Window,
    dark: Gcontext,
    light: Gcontext,
    lines: Vec<Line>,
    last: u32,
    /// before it is enlarged
    size: (u16, u16),
    scale: u16,
}

impl Panel {
    pub fn new(c: &RustConnection, root: Window, scale: u16) -> Res<Panel> {
        let (win, font, dark, light) = (c.generate_id()?, c.generate_id()?, c.generate_id()?, c.generate_id()?);
        let aux = CreateWindowAux::new().override_redirect(1).background_pixel(0x30_30_30).event_mask(EventMask::EXPOSURE | EventMask::BUTTON_PRESS);
        c.create_window(COPY_DEPTH_FROM_PARENT, win, root, 0, 0, 1, 1, 0, WindowClass::INPUT_OUTPUT, COPY_FROM_PARENT, &aux)?;
        c.open_font(font, b"fixed")?.check()?;
        c.create_gc(dark, win, &CreateGCAux::new().foreground(0xff_ff_ff).background(0x30_30_30).font(font))?;
        c.create_gc(light, win, &CreateGCAux::new().foreground(0).background(0xd0_d0_d0).font(font))?;
        Ok(Panel { win, dark, light, lines: vec![], last: 0, size: (1, 1), scale })
    }

    pub fn add(&mut self, text: String, send: Option<PathBuf>) -> u32 {
        self.last += 1;
        self.lines.insert(0, Line { id: self.last, text, send });
        self.last
    }

    pub fn line(&mut self, id: u32) -> Option<&mut Line> {
        self.lines.iter_mut().find(|l| l.id == id)
    }

    pub fn close(&mut self, id: u32) {
        self.lines.retain(|l| l.id != id);
    }

    /// To the lower edge of a screen of this size, on top, and drawn anew.
    pub fn show(&mut self, c: &RustConnection, (w, h): (u16, u16)) -> Res<()> {
        let n = self.lines.len().min(LINES).min(usize::from(h / (LINE * self.scale))) as u16;
        if n == 0 {
            c.unmap_window(self.win)?;
            return Ok(());
        }
        self.size = (w.div_ceil(self.scale), n * LINE);
        let n = n * self.scale;
        let aux = ConfigureWindowAux::new().x(0).y(i32::from(h - n * LINE)).width(u32::from(w)).height(u32::from(n * LINE)).stack_mode(StackMode::ABOVE);
        c.configure_window(self.win, &aux)?;
        c.map_window(self.win)?;
        self.draw(c)
    }

    /// left edges and widths of the two buttons
    fn buttons(&self) -> [(u16, u16); 2] {
        let width = |t: &[u8]| t.len() as u16 * CHAR + 2 * PAD;
        let close = self.size.0.saturating_sub(width(CLOSE) + PAD);
        [(close.saturating_sub(width(SEND) + PAD), width(SEND)), (close, width(CLOSE))]
    }

    pub fn draw(&self, c: &RustConnection) -> Res<()> {
        if self.scale == 1 {
            c.clear_area(false, self.win, 0, 0, 0, 0)?;
            return self.draw_on(c, self.win);
        }
        let ((w, h), pixmap) = (self.size, c.generate_id()?);
        c.create_pixmap(DEPTH, pixmap, self.win, w, h)?;
        c.change_gc(self.light, &ChangeGCAux::new().foreground(0x30_30_30))?;
        c.poly_fill_rectangle(pixmap, self.light, &[Rectangle { x: 0, y: 0, width: w, height: h }])?;
        self.draw_on(c, pixmap)?;
        let small = c.get_image(ImageFormat::Z_PIXMAP, pixmap, 0, 0, w, h, !0)?.reply()?.data;
        c.free_pixmap(pixmap)?;
        let s = usize::from(self.scale);
        // row by row: that fits in a request at any width
        for (row, y) in small.chunks_exact(4 * usize::from(w)).zip(0..h) {
            let large: Vec<u8> = row.chunks_exact(4).flat_map(|p| p.repeat(s)).collect();
            c.put_image(ImageFormat::Z_PIXMAP, self.win, self.light, w * self.scale, self.scale, 0, (y * self.scale) as i16, 0, DEPTH, &large.repeat(s))?;
        }
        Ok(())
    }

    fn draw_on(&self, c: &RustConnection, to: Drawable) -> Res<()> {
        let [send, close] = self.buttons();
        for (l, i) in self.lines.iter().zip(0..self.size.1 / LINE) {
            let y = i * LINE;
            let room = (if l.send.is_some() { send.0 } else { close.0 }).saturating_sub(2 * PAD) / CHAR;
            let mut text: Vec<u8> = l.text.chars().map(|ch| if (' '..='~').contains(&ch) { ch as u8 } else { b'?' }).collect();
            text.truncate(usize::from(room.min(255)));
            c.image_text8(to, self.dark, PAD as i16, (y + 17) as i16, &text)?;
            let button = |(x, w): (u16, u16), t: &[u8]| -> Res<()> {
                c.change_gc(self.light, &ChangeGCAux::new().foreground(0xd0_d0_d0))?;
                c.poly_fill_rectangle(to, self.light, &[Rectangle { x: x as i16, y: (y + 3) as i16, width: w, height: LINE - 6 }])?;
                c.change_gc(self.light, &ChangeGCAux::new().foreground(0))?;
                c.image_text8(to, self.light, (x + PAD) as i16, (y + 17) as i16, t)?;
                Ok(())
            };
            if l.send.is_some() {
                button(send, SEND)?;
            }
            button(close, CLOSE)?;
        }
        Ok(())
    }

    pub fn click(&self, x: i16, y: i16) -> Option<Click> {
        let (x, y) = (u16::try_from(x).ok()? / self.scale, u16::try_from(y).ok()? / self.scale);
        let l = self.lines.get(usize::from(y / LINE)).filter(|_| y < self.size.1)?;
        let on = |(left, w): (u16, u16)| (left..left + w).contains(&x);
        let [send, close] = self.buttons();
        match () {
            () if on(close) => Some(Click::Close(l.id)),
            () if on(send) && l.send.is_some() => Some(Click::Send(l.id)),
            () => None,
        }
    }
}
