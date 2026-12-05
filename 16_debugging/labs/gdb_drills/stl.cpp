// stl.cpp: containers to print, and an exception to catch where it is thrown
#include <map>
#include <stdexcept>
#include <string>
#include <vector>
#include <cstdio>
static int lookup(const std::map<std::string, int> &m, const std::string &k) {
    auto it = m.find(k);
    if (it == m.end()) throw std::out_of_range("no key " + k);
    return it->second;
}
int main() {
    std::vector<int> v{3, 1, 4, 1, 5};
    std::map<std::string, int> port{{"ssh", 22}, {"http", 80}, {"https", 443}};
    try { std::printf("%d\n", lookup(port, "http")); std::printf("%d\n", lookup(port, "dns")); }
    catch (const std::exception &e) { std::printf("caught: %s, v has %zu\n", e.what(), v.size()); }
}
