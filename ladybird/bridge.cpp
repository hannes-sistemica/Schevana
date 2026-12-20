// schevana-bridge: one of Ladybird's web views without a window of its own,
// for Schevana's Browser app (demo/browser.sls), which runs this program
// and shows its frames in a Schevana window.
//
// Schevana writes commands to stdin, one a line:
//
//   load URL                 size W H (device pixels)
//   move X Y BUTTONS MODS    down X Y BUTTON BUTTONS MODS CLICKS
//   up X Y BUTTON BUTTONS MODS
//   wheel X Y DX DY MODS     (DX, DY in pixels)
//   key down|up NAME MODS    (a key by Ladybird's name: Left, Return, ...)
//   text CODEPOINT MODS      (a character typed)
//   back   forward   reload
//   pagetext ID              (the page's text, answered by PTXT)
//   js ID CODE               (CODE run as the console runs it, answered by
//                            JSRS; one line, so a newline in it is \n)
//
// BUTTON and BUTTONS are LibWeb's mouse buttons (1 primary, 2 secondary,
// 4 middle), MODS its key modifiers (1 Alt, 2 Ctrl, 4 Shift, 8 Super).
//
// The bridge writes messages to stdout, each a four-letter kind, a length
// in bytes as a little-endian u32, and that many bytes:
//
//   FRAM  width and height as u32s, then the pixels, row by row, 4 bytes
//         each (B, G, R, A)
//   TITL  the page's title     URL_  its URL     LOAD  it has loaded
//   CURS  the cursor's CSS name
//   PTXT  ID, a newline, then the page's text (or nothing, if it couldn't
//         be had)
//   JSRS  ID, a tab, the value's type (undefined, null, boolean, number,
//         string, bigint, object), a tab, then the value as text

#include <AK/LexicalPath.h>
#include <AK/StringView.h>
#include <AK/Utf16String.h>
#include <LibCore/EventLoop.h>
#include <LibCore/Notifier.h>
#include <LibCore/System.h>
#include <LibGfx/Bitmap.h>
#include <LibGfx/Cursor.h>
#include <LibGfx/SharedImageBuffer.h>
#include <LibGfx/SystemTheme.h>
#include <LibMain/Main.h>
#include <LibWebCommon/Page/InputEvent.h>
#include <LibWebCommon/UIEvents/KeyCode.h>
#include <LibWebView/Application.h>
#include <LibWebView/HeadlessWebView.h>
#include <LibWebView/PageBackingStores.h>
#include <LibWebView/URL.h>
#include <LibWebView/Utilities.h>
#include <LibWebCommon/WebView/Debugger.h>
#include <LibWebCommon/WebView/PageInfo.h>
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <unistd.h>

namespace {

class BridgeApplication : public WebView::Application {
    WEB_VIEW_APPLICATION(BridgeApplication)

    BridgeApplication() = default;

    virtual void create_platform_options(WebView::BrowserOptions& browser_options, WebView::RequestServerOptions&, WebView::WebContentOptions&) override
    {
        browser_options.headless_mode = WebView::HeadlessMode::Manual;
        browser_options.disable_sql_database = WebView::DisableSQLDatabase::Yes;
    }
    virtual bool should_coordinate_browser_process() const override { return false; }
};

FILE* frames_out = nullptr;

void send(StringView kind, ReadonlyBytes head, ReadonlyBytes body = {})
{
    u32 length = head.size() + body.size();
    fwrite(kind.characters_without_null_termination(), 1, 4, frames_out);
    fwrite(&length, 4, 1, frames_out);
    fwrite(head.data(), 1, head.size(), frames_out);
    if (!body.is_empty())
        fwrite(body.data(), 1, body.size(), frames_out);
    fflush(frames_out);
}

void send_text(StringView kind, StringView text)
{
    send(kind, text.bytes());
}

// The frame the view shows now, as B, G, R, A rows, whichever order its
// bitmap keeps. A frame painted on the GPU has no bitmap here.
void send_frame(WebView::HeadlessWebView& view)
{
    auto frame = view.backing_stores().displayed_frame();
    if (!frame.has_value() || !frame->shared_image_buffer)
        return;
    auto bitmap = frame->shared_image_buffer->bitmap_if_present();
    if (!bitmap)
        return;
    u32 width = bitmap->width();
    u32 height = bitmap->height();
    auto red_is_low_byte = bitmap->format() == Gfx::BitmapFormat::RGBA8888 || bitmap->format() == Gfx::BitmapFormat::RGBx8888;
    Vector<u8> pixels;
    pixels.resize(static_cast<size_t>(width) * height * 4);
    auto* out = pixels.data();
    for (u32 y = 0; y < height; ++y) {
        auto const* row = bitmap->scanline(y);
        for (u32 x = 0; x < width; ++x) {
            u32 pixel = row[x];
            u8 low = pixel & 0xff;
            u8 middle = (pixel >> 8) & 0xff;
            u8 high = (pixel >> 16) & 0xff;
            *out++ = red_is_low_byte ? high : low;
            *out++ = middle;
            *out++ = red_is_low_byte ? low : high;
            *out++ = 0xff;
        }
    }
    u32 head[2] = { width, height };
    send("FRAM"sv, { reinterpret_cast<u8 const*>(head), sizeof head }, pixels.span());
}

// A key by Ladybird's name for it, or none for a name it doesn't know
// (key_code_from_string stops the program there).
Optional<Web::UIEvents::KeyCode> key_named(StringView name)
{
#define __ENUMERATE_KEY_CODE(key, ui_name, code) \
    if (name == ui_name##sv)                     \
        return Web::UIEvents::KeyCode::Key_##key;
    ENUMERATE_KEY_CODES
#undef __ENUMERATE_KEY_CODE
    return {};
}

Web::MouseEvent mouse_event(Web::MouseEvent::Type type, int x, int y, unsigned button, unsigned buttons, unsigned mods)
{
    Web::MouseEvent event {};
    event.type = type;
    event.position = { x, y };
    event.screen_position = event.position;
    event.button = static_cast<Web::UIEvents::MouseButton>(button);
    event.buttons = static_cast<Web::UIEvents::MouseButton>(buttons);
    event.modifiers = static_cast<Web::UIEvents::KeyModifier>(mods);
    return event;
}

Web::KeyEvent key_event(Web::KeyEvent::Type type, Web::UIEvents::KeyCode key, unsigned mods, u32 code_point, bool insert)
{
    Web::KeyEvent event {};
    event.type = type;
    event.key = key;
    event.modifiers = static_cast<Web::UIEvents::KeyModifier>(mods);
    event.code_point = code_point;
    event.should_insert_text = insert;
    return event;
}

// The ids of the scripts sent to the console, oldest first: the console
// answers them in the order they were sent.
Vector<String> pending_scripts;

String value_text(WebView::DebuggerValue const& value, StringView& type)
{
    switch (value.type) {
    case WebView::DebuggerValueType::Undefined:
    case WebView::DebuggerValueType::Uninitialized:
        type = "undefined"sv;
        return {};
    case WebView::DebuggerValueType::Null:
        type = "null"sv;
        return {};
    case WebView::DebuggerValueType::Boolean:
        type = "boolean"sv;
        return value.boolean_value ? "true"_string : "false"_string;
    case WebView::DebuggerValueType::Number:
        type = "number"sv;
        return String::number(value.number_value);
    case WebView::DebuggerValueType::String:
        type = "string"sv;
        return value.text.to_utf8();
    case WebView::DebuggerValueType::BigInt:
        type = "bigint"sv;
        return value.text.to_utf8();
    case WebView::DebuggerValueType::Object:
        type = "object"sv;
        return value.object_class;
    }
    VERIFY_NOT_REACHED();
}

void handle(WebView::HeadlessWebView& view, StringView line)
{
    auto parts = line.split_view(' ');
    if (parts.is_empty())
        return;
    auto word = parts[0];
    auto number = [&](size_t i) { return i < parts.size() ? parts[i].to_number<int>().value_or(0) : 0; };

    if (word == "load"sv && parts.size() >= 2) {
        if (auto url = WebView::sanitize_url(line.substring_view(5)); url.has_value())
            view.load_from_browser_ui(*url);
    } else if (word == "size"sv) {
        view.reset_viewport_size({ max(1, number(1)), max(1, number(2)) });
    } else if (word == "move"sv) {
        view.enqueue_input_event(mouse_event(Web::MouseEvent::Type::MouseMove, number(1), number(2), 0, number(3), number(4)));
    } else if (word == "down"sv) {
        auto event = mouse_event(Web::MouseEvent::Type::MouseDown, number(1), number(2), number(3), number(4), number(5));
        event.click_count = max(1, number(6));
        view.enqueue_input_event(move(event));
    } else if (word == "up"sv) {
        auto event = mouse_event(Web::MouseEvent::Type::MouseUp, number(1), number(2), number(3), number(4), number(5));
        event.click_count = 1;
        view.enqueue_input_event(move(event));
    } else if (word == "wheel"sv) {
        auto event = mouse_event(Web::MouseEvent::Type::MouseWheel, number(1), number(2), 0, 0, number(5));
        event.wheel_delta_x = number(3);
        event.wheel_delta_y = number(4);
        event.wheel_delta_precision = Web::WheelDeltaPrecision::Precise;
        event.wheel_tick_120ths_x = Web::wheel_tick_120ths_from_pixel_delta(event.wheel_delta_x, Web::WheelDeltaPrecision::Precise);
        event.wheel_tick_120ths_y = Web::wheel_tick_120ths_from_pixel_delta(event.wheel_delta_y, Web::WheelDeltaPrecision::Precise);
        view.enqueue_input_event(move(event));
    } else if (word == "key"sv && parts.size() >= 4) {
        auto key = key_named(parts[2]);
        if (!key.has_value())
            return;
        auto type = parts[1] == "up"sv ? Web::KeyEvent::Type::KeyUp : Web::KeyEvent::Type::KeyDown;
        u32 code_point = *key == Web::UIEvents::Key_Return ? '\n' : *key == Web::UIEvents::Key_Tab ? '\t' : 0;
        view.enqueue_input_event(key_event(type, *key, number(3), code_point,
            type == Web::KeyEvent::Type::KeyDown && code_point != 0));
    } else if (word == "text"sv) {
        u32 code_point = number(1);
        auto key = Web::UIEvents::code_point_to_key_code(code_point);
        view.enqueue_input_event(key_event(Web::KeyEvent::Type::KeyDown, key, number(2), code_point, true));
        view.enqueue_input_event(key_event(Web::KeyEvent::Type::KeyUp, key, number(2), code_point, false));
    } else if (word == "back"sv) {
        view.traverse_the_history_by_delta(-1);
    } else if (word == "forward"sv) {
        view.traverse_the_history_by_delta(1);
    } else if (word == "reload"sv) {
        view.reload();
    } else if (word == "pagetext"sv && parts.size() >= 2) {
        auto id = MUST(String::from_utf8(parts[1]));
        view.request_internal_page_info(WebView::PageInfoType::Text)
            ->when_resolved([id](String const& text) {
                send_text("PTXT"sv, MUST(String::formatted("{}\n{}", id, text)));
            })
            .when_rejected([id](auto const&) {
                send_text("PTXT"sv, MUST(String::formatted("{}\n", id)));
            });
    } else if (word == "js"sv && parts.size() >= 3) {
        auto code = line.substring_view(parts[0].length() + parts[1].length() + 2);
        pending_scripts.append(MUST(String::from_utf8(parts[1])));
        view.js_console_input(MUST(MUST(String::from_utf8(code)).replace("\\n"sv, "\n"sv, ReplaceMode::All)));
    }
}

}

ErrorOr<int> ladybird_main(Main::Arguments arguments)
{
    MUST(Core::System::signal(SIGPIPE, SIG_IGN));

    // stdout carries the frames: what Ladybird prints goes to stderr.
    auto frames_fd = dup(STDOUT_FILENO);
    if (frames_fd < 0 || dup2(STDERR_FILENO, STDOUT_FILENO) < 0)
        return Error::from_syscall("dup"sv, errno);
    frames_out = fdopen(frames_fd, "w");
    if (!frames_out)
        return Error::from_string_literal("could not open the frames' stream");

    auto app = TRY(BridgeApplication::create(arguments));

    auto theme_path = LexicalPath::join(WebView::s_ladybird_resource_root, "themes"sv, "Default.ini"sv);
    auto theme = TRY(Gfx::load_system_theme(theme_path.string()));
    auto view = TRY(WebView::HeadlessWebView::try_create(move(theme), { 1024, 768 }));

    view->on_ready_to_paint = [&] { send_frame(*view); };
    view->on_title_change = [](Utf16String const& title) { send_text("TITL"sv, title.to_utf8()); };
    view->on_url_change = [](URL::URL const& url) { send_text("URL_"sv, url.serialize()); };
    view->on_load_finish = [](URL::URL const&) { send_text("LOAD"sv, ""sv); };
    view->on_received_js_console_result = [](WebView::DebuggerValue value) {
        if (pending_scripts.is_empty())
            return;
        auto id = pending_scripts.take_first();
        StringView type;
        auto text = value_text(value, type);
        send_text("JSRS"sv, MUST(String::formatted("{}\t{}\t{}", id, type, text)));
    };
    view->on_cursor_change = [](Gfx::Cursor const& cursor) {
        cursor.visit(
            [](Gfx::StandardCursor standard) { send_text("CURS"sv, Gfx::standard_cursor_to_string(standard)); },
            [](auto const&) { send_text("CURS"sv, "default"sv); });
    };

    ByteBuffer pending;
    auto notifier = Core::Notifier::construct(STDIN_FILENO, Core::Notifier::Type::Read);
    notifier->on_activation = [&] {
        u8 buffer[4096];
        auto n = read(STDIN_FILENO, buffer, sizeof buffer);
        if (n <= 0) {
            Core::EventLoop::current().quit(0);
            return;
        }
        pending.append(buffer, n);
        for (;;) {
            auto at = StringView { pending.bytes() }.find('\n');
            if (!at.has_value())
                break;
            handle(*view, StringView { pending.bytes().slice(0, *at) });
            pending = MUST(pending.slice(*at + 1, pending.size() - *at - 1));
        }
    };

    return Core::EventLoop::current().exec();
}
