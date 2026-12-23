// Checks the name filter directly. No sysctl is called, so a broken filter cannot reach the forbidden names.
#include "../src/app/cm_native.c"
#include <assert.h>
int main(void) {
    assert(!cm_name_ok("debug.arlhwp"));
    assert(!cm_name_ok("debug.arlhwp.status"));
    assert(!cm_name_ok("debug.arlhwp_epp"));
    assert(cm_name_ok("debug.hphwp.status"));
    assert(cm_name_ok("kern.boottime"));
    puts("native: name filter ok");
    return 0;
}
