// Harness for t/renderer_frame_bounds.t. The real update(), draw() and
// set_values() are pasted in at REAL_RENDERER_METHODS. Every frame table is a
// bounds-checked array, sized small, so an index past the end is recorded
// instead of silently corrupting the neighbouring member.
#include <cerrno>
#include <climits>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <iostream>
#include <sstream>
#include <stdexcept>
#include <string>
#include <vector>
#include <unistd.h>

using namespace std;
namespace boost {
string is_any_of(const char *s) { return s; }
void split(vector<string> &out, const string &s, const string &separators) {
    out.clear();
    size_t start = 0, end;
    while ((end = s.find_first_of(separators, start)) != string::npos) {
        out.push_back(s.substr(start, end - start));
        start = end + 1;
    }
    out.push_back(s.substr(start));
}
}
template<typename T> string ofToString(T value) { ostringstream s; s << value; return s.str(); }
unsigned long long now_us = 1000;
unsigned long long ofGetSystemTimeMicros() { return now_us; }
int ofGetWindowWidth() { return 100; }
int ofGetWindowHeight() { return 100; }
bool usesDolbyVisionTransport() { return false; }

vector<string> warnings;
struct CaptureLog {
    ostringstream text;
    bool live = true;
    CaptureLog() {}
    CaptureLog(CaptureLog &&other) { other.live = false; }
    ~CaptureLog() { if (live) warnings.push_back(text.str()); }
    template<typename T> CaptureLog &operator<<(const T &value) { text << value; return *this; }
};
CaptureLog ofLogWarning(const string &) { return CaptureLog(); }
// CHECKED_FIELD_HELPER

struct ofxRPI4Window {
    static int bit_depth, colorspace_on, shader_init, isDoVi, is_std_DoVi;
    struct AVI { int output_format = 0, rgb_quant_range = 2, max_bpc = 8; };
    static AVI avi_info;
    static bool usesColourShader() { return false; }
};
int ofxRPI4Window::bit_depth = 8, ofxRPI4Window::colorspace_on = 1;
int ofxRPI4Window::shader_init = 0, ofxRPI4Window::isDoVi = 0, ofxRPI4Window::is_std_DoVi = 0;
ofxRPI4Window::AVI ofxRPI4Window::avi_info;

int violations = 0;
string first_violation;
template<typename T, int N> struct Checked {
    T cell[N];
    Checked() : cell() {}
    T &operator[](int k) {
        if (k >= 0 && k < N) return cell[k];
        if (!violations++) first_violation = "index " + ofToString(k) + " outside [0," + ofToString(N) + ")";
        static T spare;
        return spare;
    }
};

struct Image {
    bool allocated = false;
    void grabScreen(int, int, int, int) {}
    bool isAllocated() { return allocated; }
    void draw(int, int, int, int) {}
    void save(const string &) {}
};
class ofApp {
public:
    static const int MAX_FRAMES = 4, MAX_DRAWS_PER_FRAME = 3;
    template<typename T> using Frames = Checked<T, MAX_FRAMES>;
    template<typename T> using Table = Checked<Checked<T, MAX_DRAWS_PER_FRAME>, MAX_FRAMES>;
    string tmp_dir, path, p_name, m_name, draw_type, text_to_write, img_file, name;
    string previous_image, previous_draw_type, image_save, movie_name;
    int i = 0, frame = 0, frame_to_draw = 0, entered = 0, open_file = 1;
    int source_max = 255, source_range = 0, bits = 8, img_rotate = 0;
    int dim1 = 0, dim2 = 0, resolution = 0, red = 0, green = 0, blue = 0;
    int redb = 0, greenb = 0, blueb = 0, position_x = 0, position_y = 0;
    int loop_count = 0, save_images = 0, first_done = 0, n_frame = 0, to_draw = 0;
    unsigned long long last_frame_time = 0;
    Frames<unsigned long long> arr_frame_time, arr_frame_duration;
    Frames<int> n_draw;
    Frames<string> arr_name;
    Table<int> arr_red, arr_green, arr_blue, arr_redbg, arr_greenbg, arr_bluebg;
    Table<int> arr_draw, arr_dim1, arr_dim2, arr_posx, arr_posy, arr_resolution;
    Table<int> arr_rotate, arr_bits, arr_source_max, arr_source_range;
    Table<string> arr_text, arr_image;
    Image img;
    vector<int> drawn;
    void update();
    void draw();
    void set_values();
    void log(const string &) {}
    void restoreBackground() {}
    void setBackground(int, int, int) {}
    void setColor(int, int, int) {}
    void shader_begin(int) {}
    void shader_end(int) {}
    void fbo_allocate() {}
    void dovi_metadata_create() {}
    void dovi_metadata_mux() {}
    void YCbCr2RGB() {}
    void paint() { drawn.push_back(arr_red[i][to_draw]); }
    void rectangle() { paint(); }
    void circle() { paint(); }
    void triangle() { paint(); }
    void text() { paint(); }
    void image() { paint(); }
};

// REAL_RENDERER_METHODS

string draw_cmd(int value) {
    return "DRAW=RECTANGLE\nBITS=8\nDIM=10,10\nRGB=" + ofToString(value) +
        ",0,0\nBG=0,0,0\nPOSITION=0,0\nEND=1\n";
}
// FRAME_NAME/FRAME_DURATION precede FRAME, as the pattern writer emits them.
string frame_cmd(int n) {
    return "FRAME_NAME=f" + ofToString(n) + "\nFRAME_DURATION=" + ofToString(n) + "\nFRAME=1\n";
}
void load(ofApp &app, const string &commands) {
    { ofstream out(app.path.c_str(), ios::trunc); out << commands; }
    { ofstream marker((app.tmp_dir + "/running/return").c_str()); marker << "1\n"; }
    warnings.clear();
    app.update();
}
void check(bool ok, const string &message) { if (!ok) throw runtime_error(message); }
void no_overflow(const char *step) {
    check(violations == 0, string(step) + ": frame table overrun, " + first_violation);
}
// Renders until the frame index has moved through `count` frames, returning
// what each frame painted (FRAME=1 holds for 1000us; each render adds 2000us).
vector<vector<int> > play(ofApp &app, int count) {
    vector<vector<int> > seen;
    int last = -1;
    for (int guard = 0; guard < 100 && (int)seen.size() < count; ++guard) {
        int shown = app.i;
        app.drawn.clear();
        app.draw();
        now_us += 2000;
        if (shown != last) { seen.push_back(app.drawn); last = shown; }
    }
    return seen;
}
int limit_warnings(const char *word) {
    int n = 0;
    for (size_t k = 0; k < warnings.size(); ++k)
        if (warnings[k].find("limit") != string::npos && warnings[k].find(word) != string::npos) ++n;
    return n;
}

int main(int argc, char **argv) {
    try {
        if (argc != 2) throw runtime_error("fixture directory required");
        ofApp app;
        app.tmp_dir = argv[1];
        app.path = app.tmp_dir + "/operations.txt";

        // Ordinary pattern: unchanged parse and playback, nothing logged.
        load(app, draw_cmd(10) + draw_cmd(20) + frame_cmd(1) + draw_cmd(30) + frame_cmd(2));
        no_overflow("valid pattern");
        check(app.frame == 2 && app.n_draw[0] == 2 && app.n_draw[1] == 1, "valid pattern frame/draw counts");
        check(app.arr_red[0][1] == 20 && app.arr_red[1][0] == 30, "valid pattern draw values");
        check(app.arr_name[1] == "f2" && app.arr_frame_duration[1] == 2000 && app.arr_frame_time[0] == 1000,
              "valid pattern frame metadata");
        check(warnings.empty(), "valid pattern logged a warning");
        vector<vector<int> > seen = play(app, 3);
        check(seen.size() == 3 && seen[0] == vector<int>({10, 20}) && seen[1] == vector<int>({30}) &&
              seen[2] == vector<int>({10, 20}), "valid pattern playback");

        // Exactly MAX_FRAMES frames fill the tables; closing the last one
        // must not touch a slot past the end.
        string full;
        for (int n = 1; n <= ofApp::MAX_FRAMES; ++n) full += draw_cmd(n) + frame_cmd(n);
        load(app, full);
        no_overflow("MAX_FRAMES frames");
        check(app.frame == ofApp::MAX_FRAMES, "all MAX_FRAMES frames kept");
        check(warnings.empty(), "a full but valid pattern logged a warning");
        seen = play(app, ofApp::MAX_FRAMES + 1);
        no_overflow("MAX_FRAMES playback");
        check(seen.size() == (size_t)ofApp::MAX_FRAMES + 1 && seen[ofApp::MAX_FRAMES - 1] == vector<int>({ofApp::MAX_FRAMES}) &&
              seen[ofApp::MAX_FRAMES] == vector<int>({1}), "full pattern plays every frame then loops");

        // More frames than fit: the extra ones are dropped and logged once.
        string over;
        for (int n = 1; n <= ofApp::MAX_FRAMES + 3; ++n) over += draw_cmd(n) + frame_cmd(n);
        over += draw_cmd(99);
        load(app, over);
        no_overflow("too many frames");
        check(app.frame == ofApp::MAX_FRAMES, "frame count capped");
        check(app.arr_red[ofApp::MAX_FRAMES - 1][0] == ofApp::MAX_FRAMES && app.arr_name[ofApp::MAX_FRAMES - 1] ==
              "f" + ofToString(ofApp::MAX_FRAMES), "frames inside the limit kept intact");
        check(limit_warnings("FRAME") == 1, "dropped frames not logged exactly once");
        seen = play(app, ofApp::MAX_FRAMES + 1);
        no_overflow("too many frames playback");
        check(seen.back() == vector<int>({1}), "capped pattern loops back to the first frame");

        // More draws in a frame than fit: the extra draws are dropped.
        string crowded;
        for (int n = 1; n <= ofApp::MAX_DRAWS_PER_FRAME + 2; ++n) crowded += draw_cmd(n);
        load(app, crowded + frame_cmd(1) + draw_cmd(50) + frame_cmd(2));
        no_overflow("too many draws");
        check(app.frame == 2 && app.n_draw[0] == ofApp::MAX_DRAWS_PER_FRAME && app.n_draw[1] == 1, "draw count capped");
        check(app.arr_red[0][ofApp::MAX_DRAWS_PER_FRAME - 1] == ofApp::MAX_DRAWS_PER_FRAME && app.arr_red[1][0] == 50,
              "draws inside the limit kept intact");
        check(limit_warnings("draws") == 1, "dropped draws not logged exactly once");
        seen = play(app, 1);
        check(seen[0].size() == (size_t)ofApp::MAX_DRAWS_PER_FRAME, "full frame draws every stored draw");

        // Saving a full frame reads the slot after the last draw.
        app.img.allocated = true;
        app.i = 0;
        app.save_images = 1;
        app.first_done = 0;
        for (int n = 0; n < 6 && app.i == 0; ++n) { app.drawn.clear(); app.draw(); }
        app.save_images = 0;
        app.img.allocated = false;
        no_overflow("saving a full frame");

        // draw() keeps its frame index and draw count inside the tables.
        app.i = ofApp::MAX_FRAMES + 5;
        app.drawn.clear();
        app.draw();
        no_overflow("frame index past the table");
        app.i = 0;
        app.n_draw[0] = ofApp::MAX_DRAWS_PER_FRAME + 4;
        app.drawn.clear();
        app.draw();
        no_overflow("draw count past the table");
        check(app.drawn.size() == (size_t)ofApp::MAX_DRAWS_PER_FRAME, "draw count clamped to the table");

        puts("frame tables stay in bounds");
        return 0;
    } catch (const exception &error) {
        cerr << error.what() << endl;
        return 1;
    }
}
