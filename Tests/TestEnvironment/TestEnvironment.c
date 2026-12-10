#include "TestEnvironment.h"
#include <stdlib.h>
#include <unistd.h>

// The data folder refuses the user's own under tests (DataFolder.swift). scripts/test-safe sets
// one; a run without it (xcodebuild) gets a temporary one before any test code runs.
static const char *home;

__attribute__((constructor)) static void pointAtATemporaryHome(void) {
    const char *set = getenv("AGENTBOARD_HOME");
    if (set && *set) { home = set; return; }
    char folder[] = "/tmp/agentboard-test.XXXXXX";
    if (mkdtemp(folder)) {
        setenv("AGENTBOARD_HOME", folder, 1);
        home = getenv("AGENTBOARD_HOME");
    }
}

const char *testEnvironmentHome(void) { return home; }
