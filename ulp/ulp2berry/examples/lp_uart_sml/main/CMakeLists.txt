# Register the component
idf_component_register(SRCS "lp_uart_sml_main.c"
                       WHOLE_ARCHIVE
                       REQUIRES ulp)

#
# ULP support additions to component CMakeLists.txt.
#
# 1. The LP Core app name must be unique (if multiple components use LP Core).
set(ulp_app_name lp_core_${COMPONENT_NAME})

#
# 2. Build the LP core program as its own CMake project (lp_core/CMakeLists.txt),
#    so it gets its own compile options (-msave-restore etc.: LP RAM is tight).
#    ulp_embed_binary() would use IDF's generic ULP project and ignore them.
ulp_add_project(${ulp_app_name} "${CMAKE_CURRENT_SOURCE_DIR}/lp_core/")

# Add include directories to the component itself
target_include_directories(${COMPONENT_LIB} PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/lp_core/lib")
