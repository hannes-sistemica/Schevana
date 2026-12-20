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
//   key down|up NAME MODS    (a key by its DOM name: ArrowLeft, Enter, ...)
//   text CODEPOINT MODS      (a character typed)
//   back   forward   reload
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

#include <AK/LexicalPath.h>
#include <AK/StringView.h>
#include <AK/Utf16String.h>
#include <LibCore/EventLoop.h>
#include <LibCore/Notifier.h>
#include <LibCore/System.h>
#include <LibGfx/Bitmap.h>
#include <LibGfx/Cursor.h>
#include <LibGfx/SystemTheme.h>
#include <LibMain/Main.h>
#include <LibURL/Parser.h>
#include <LibWebCommon/UIEvents/KeyCode.h>
#include <LibWebView/Application.h>
#include <LibWebView/HeadlessWebView.h>
#include <LibWebView/Utilities.h>
#include <stdio.h>
#include <unistd.h>

namespace {

class BridgeApplication : public WebView::Application {
    WEB_VIEW_APPLICATION(BridgeApplication)

public:
    explicit BridgeApplication(Optional<ByteString> binary_path)
        : WebView::Application(move(binary_path))
    {
    }

private:
    virtual void create_platform_options(WebView::BrowserOptions& browser_options, WebView::RequestServerOptions&, WebView::WebContentOptions&) override
    {
        browser_options.headless_mode = WebView::HeadlessMode::Manual;
        browser_options.disable_sql_database = WebView::DisableSQLDatabase::Yes;
    }
    virtual Core::EventLoop& create_platform_event_loop() override { return Core::EventLoop::current(); }
    virtual bool should_coordinate_browser_process() const override { return false; }
};

void send(StringView kind, ReadonlyBytes head, ReadonlyBytes body = {})
{
    u32 length = head.size() + body.size();
    fwrite(kind.characters_without_null_termination(), 1, 4, stdout);
    fwrite(&length, 4, 1, stdout);
    fwrite(head.data(), 1, head.size(), stdout);
    if (!body.is_empty())
        fwrite(body.data(), 1, body.size(), stdout);
    fflush(stdout);
}

void send_text(StringView kind, StringView text)
{
    send(kind, text.bytes());
}

// The frame the view shows now, packed row by row.
void send_frame(WebView::HeadlessWebView& view)
{
    auto frame = view.backing_stores().displayed_frame();
    if (!frame.has_value() || !frame->shared_image_buffer)
        return;
    auto bitmap = frame->shared_image_buffer->bitmap_if_present();
    if (!bitmap)
        return;
    u32 width = min(bitmap->width(), frame->size.width());
    u32 height = min(bitmap->height(), frame->size.height());
    Vector<u8> pixels;
    pixels.resize(width * height * 4);
    for (u32 y = 0; y < height; ++y)
        memcpy(pixels.data() + y * width * 4, bitmap->scanline_u8(y), width * 4);
    u32 head[2] = { width, height };
    send("FRAM"sv, { reinterpret_cast<u8 const*>(head), sizeof head }, pixels.span());
}

Web::MouseEvent mouse_event(Web::MouseEvent::Type type, int x, int y, unsigned button, unsigned buttons, unsigned mods, double dx, double dy, int clicks)
{
    Web::DevicePixelPoint position { x, y };
    return Web::MouseEvent { type, position, position, static_cast<Web::UIEvents::MouseButton>(button),
        static_cast<Web::UIEvents::MouseButton>(buttons), static_cast<Web::UIEvents::KeyModifier>(mods),
        dx, dy, 0, 0, Web::WheelDeltaPrecision::Pixel, Web::ScrollGesturePhase::None, clicks, nullptr };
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
        view.enqueue_input_event(mouse_event(Web::MouseEvent::Type::MouseMove, number(1), number(2), 0, number(3), number(4), 0, 0, 0));
    } else if (word == "down"sv) {
        view.enqueue_input_event(mouse_event(Web::MouseEvent::Type::MouseDown, number(1), number(2), number(3), number(4), number(5), 0, 0, max(1, number(6))));
    } else if (word == "up"sv) {
        view.enqueue_input_event(mouse_event(Web::MouseEvent::Type::MouseUp, number(1), number(2), number(3), number(4), number(5), 0, 0, 1));
    } else if (word == "wheel"sv) {
        view.enqueue_input_event(mouse_event(Web::MouseEvent::Type::MouseWheel, number(1), number(2), 0, 0, number(5), number(3), number(4), 0));
    } else if (word == "key"sv && parts.size() >= 4) {
        auto type = parts[1] == "up"sv ? Web::KeyEvent::Type::KeyUp : Web::KeyEvent::Type::KeyDown;
        auto key = Web::UIEvents::key_code_from_string(Utf16String::from_utf8(parts[2]));
        u32 code_point = key == Web::UIEvents::Key_Return ? '\n' : key == Web::UIEvents::Key_Tab ? '\t' : 0;
        auto mods = static_cast<Web::UIEvents::KeyModifier>(number(3));
        view.enqueue_input_event(Web::KeyEvent { type, key, mods, code_point, false, false, nullptr });
    } else if (word == "text"sv) {
        u32 code_point = number(1);
        auto mods = static_cast<Web::UIEvents::KeyModifier>(number(2));
        auto key = Web::UIEvents::code_point_to_key_code(code_point);
        view.enqueue_input_event(Web::KeyEvent { Web::KeyEvent::Type::KeyDown, key, mods, code_point, false, true, nullptr });
        view.enqueue_input_event(Web::KeyEvent { Web::KeyEvent::Type::KeyUp, key, mods, code_point, false, false, nullptr });
    } else if (word == "back"sv) {
        view.traverse_the_history_by_delta(-1);
    } else if (word == "forward"sv) {
        view.traverse_the_history_by_delta(1);
    } else if (word == "reload"sv) {
        view.reload();
    }
}

}

ErrorOr<int> ladybird_main(Main::Arguments arguments)
{
    // stdout carries the frames: what Ladybird would print goes to stderr.
    auto frames = TRY(Core::System::dup(STDOUT_FILENO));
    TRY(Core::System::dup2(STDERR_FILENO, STDOUT_FILENO));
    if (!freopen("/dev/null", "w", stdout) || !(stdout = fdopen(frames, "w")))
        return Error::from_string_literal("could not set up stdout for frames");

    Core::EventLoop event_loop;
    auto binary_path = TRY(Core::System::current_executable_path());
    auto app = TRY(BridgeApplication::create(arguments, binary_path));

    auto theme = TRY(Gfx::load_system_theme(LexicalPath::join(WebView::s_ladybird_resource_root, "themes"sv, "Default.ini"sv).string()));
    auto view = WebView::HeadlessWebView::create(theme, { 1024, 768 });

    view->on_ready_to_paint = [&] { send_frame(*view); };
    view->on_title_change = [](Utf16String const& title) { send_text("TITL"sv, title.to_utf8()); };
    view->on_url_change = [](URL::URL const& url) { send_text("URL_"sv, url.serialize()); };
    view->on_load_finish = [](URL::URL const&) { send_text("LOAD"sv, ""sv); };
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
            event_loop.quit(0);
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

    return app->execute();
}
