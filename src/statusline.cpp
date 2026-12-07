// ongoings status line
// Claude Code pipes session JSON into stdin. We pull out "transcript_path",
// scan that transcript backwards for the latest "[ongoings N/M] step" marker
// Claude wrote, and print a progress bar.
//
// Build: g++ -O2 -std=c++17 -o ongoings-status src/statusline.cpp

#include <fstream>
#include <iostream>
#include <iterator>
#include <string>
#include <vector>

// Find "key":"value" in raw JSON text and return value (unescapes \" and \\ only).
static std::string json_string(const std::string& json, const std::string& key) {
    std::string needle = "\"" + key + "\"";
    size_t p = json.find(needle);
    if (p == std::string::npos) return "";
    p = json.find(':', p + needle.size());
    if (p == std::string::npos) return "";
    p = json.find('"', p);
    if (p == std::string::npos) return "";
    std::string out;
    for (size_t i = p + 1; i < json.size(); ++i) {
        char c = json[i];
        if (c == '\\' && i + 1 < json.size()) { out += json[++i]; continue; }
        if (c == '"') break;
        out += c;
    }
    return out;
}

struct Progress { int done = 0, total = 0; std::string step; };

// Try to parse "[ongoings 3/7] Running tests" starting at pos. Fails on
// anything without real digits, so the example text in the instructions
// ("[ongoings N/M] ...") never matches.
static bool parse_marker(const std::string& s, size_t pos, Progress& out) {
    size_t i = pos + std::string("[ongoings ").size();
    auto read_int = [&](int& v) {
        size_t start = i;
        v = 0;
        while (i < s.size() && isdigit((unsigned char)s[i])) v = v * 10 + (s[i++] - '0');
        return i > start;
    };
    if (!read_int(out.done)) return false;
    if (i >= s.size() || s[i++] != '/') return false;
    if (!read_int(out.total) || out.total <= 0) return false;
    if (i >= s.size() || s[i++] != ']') return false;
    while (i < s.size() && s[i] == ' ') ++i;
    // Step text ends at an escaped newline (\n inside JSON) or a closing quote.
    std::string step;
    while (i < s.size() && s[i] != '"' && !(s[i] == '\\' && i + 1 < s.size() && s[i + 1] == 'n'))
        step += s[i++];
    out.step = step;
    if (out.done > out.total) out.done = out.total;
    return true;
}

int main() {
    std::string input((std::istreambuf_iterator<char>(std::cin)), std::istreambuf_iterator<char>());
    std::string path = json_string(input, "transcript_path");
    if (path.empty()) return 0;

    std::ifstream f(path);
    if (!f) return 0;
    std::vector<std::string> lines;
    for (std::string line; std::getline(f, line);) lines.push_back(std::move(line));

    const std::string tag = "[ongoings ";
    Progress p;
    bool found = false;
    // Newest line first; within a line, last marker first.
    for (auto it = lines.rbegin(); it != lines.rend() && !found; ++it) {
        if (it->find("\"assistant\"") == std::string::npos) continue;  // only Claude's messages
        size_t pos = it->rfind(tag);
        while (pos != std::string::npos && !found) {
            found = parse_marker(*it, pos, p);
            if (pos == 0) break;
            pos = it->rfind(tag, pos - 1);
        }
    }
    if (!found) return 0;  // print nothing when there's no task in progress

    const int width = 20;
    int filled = p.done * width / p.total;
    std::string bar;
    for (int i = 0; i < width; ++i) bar += (i < filled) ? "█" : "░";

    const char* color = (p.done == p.total) ? "\033[32m" : "\033[36m";  // green when done, cyan otherwise
    std::cout << color << bar << "\033[0m " << p.done << "/" << p.total;
    if (!p.step.empty()) std::cout << " · " << p.step;
    std::cout << "\n";
}
