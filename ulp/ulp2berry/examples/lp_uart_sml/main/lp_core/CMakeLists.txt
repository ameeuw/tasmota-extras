cmake_minimum_required(VERSION 3.16)

# Project/target name is passed from the main project
project(${ULP_APP_NAME})

# Import the ULP project helper functions
include(IDFULPProject)

# Create executable
add_executable(${ULP_APP_NAME} main.c lib/sml.c)
target_include_directories(${ULP_APP_NAME} PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/lib")

# Apply default compile options
ulp_apply_default_options(${ULP_APP_NAME})

# Apply default sources provided by the IDF ULP component
ulp_apply_default_sources(${ULP_APP_NAME})

# Add targets for building the binary
ulp_add_build_binary_targets(${ULP_APP_NAME})

# Set custom compile flags (LP RAM is 8 KB for code, data, history ring and stack)
# -msave-restore: shared prologue/epilogue routines
# -fno-tree-loop-distribute-patterns: don't turn byte loops into memcpy/memset
#   calls (newlib's versions cost LP RAM)
# -flto: about 480 B less code (main.c + sml.c + IDF LP sources)
target_compile_options(${ULP_APP_NAME} PRIVATE -msave-restore -fno-tree-loop-distribute-patterns -flto)
target_link_options(${ULP_APP_NAME} PRIVATE -msave-restore -flto -Os)
