cmake_minimum_required(VERSION 3.22)
project(CosetLinux VERSION 1.0.0 LANGUAGES CXX)
if(NOT CMAKE_SYSTEM_NAME STREQUAL "Linux")
    message(FATAL_ERROR "This target uses Linux process and filesystem isolation.")
endif()
set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_AUTOMOC ON)
set(CMAKE_AUTORCC ON)
find_program(CARGO cargo REQUIRED)
find_package(Qt6 6.4 REQUIRED COMPONENTS Widgets Pdf Concurrent DBus Network)
find_program(SWIFT swift REQUIRED)
option(COSET_LOOPBACK_TESTS "Build an isolated client for the loopback test relay" OFF)
set(BUILD_KIND "swift")
if(COSET_LOOPBACK_TESTS)
    set(BUILD_KIND "swift-qa")
    set(CARGO_OPTIONS --features coset/loopback-tests)
    set(SWIFT_OPTIONS -Xswiftc -DCOSET_QA)
endif()
find_package(PkgConfig REQUIRED)
pkg_check_modules(SECRET REQUIRED libsecret-1)
pkg_check_modules(ENCHANT REQUIRED enchant-2)
pkg_check_modules(POPPLER REQUIRED IMPORTED_TARGET poppler-qt6)
pkg_check_modules(SECCOMP REQUIRED IMPORTED_TARGET libseccomp)

get_filename_component(ROOT "${CMAKE_CURRENT_SOURCE_DIR}/.." ABSOLUTE)
find_package(Python3 REQUIRED COMPONENTS Interpreter)
execute_process(COMMAND "${Python3_EXECUTABLE}" -B "${ROOT}/scripts/typeset.py"
    COMMAND_ERROR_IS_FATAL ANY)
set(COSET_BUILD "" CACHE STRING "Use rcN, devN or an empty string for a stable release")
set(COSET_VERSION "${PROJECT_VERSION}")
set(DEB_VERSION "${PROJECT_VERSION}")
if(NOT COSET_BUILD STREQUAL "")
    if(NOT COSET_BUILD MATCHES "^(dev|rc)[1-9][0-9]*$")
        message(FATAL_ERROR "Invalid Coset version suffix")
    endif()
    string(APPEND COSET_VERSION "-${COSET_BUILD}")
    string(APPEND DEB_VERSION "~${COSET_BUILD}")
endif()
set(RUST_DIR "${CMAKE_BINARY_DIR}/cargo" CACHE PATH "Cargo target directory")
# Qt sessions and Swift features share the same engine image. Link dynamically
# so a Rust-only change also reaches SwiftPM's incremental builds.
set(SESSION "${CMAKE_BINARY_DIR}/libcoset_desktop.so")
add_custom_target(coset-rust
    COMMAND "${CARGO}" build --locked --release --target-dir "${RUST_DIR}" -p coset -p coset-desktop ${CARGO_OPTIONS}
    COMMAND "${CMAKE_COMMAND}" -E copy_if_different "${RUST_DIR}/release/coset" "${CMAKE_BINARY_DIR}/coset"
    COMMAND "${CMAKE_COMMAND}" -E copy_if_different "${RUST_DIR}/release/libcoset_desktop.so" "${SESSION}"
    WORKING_DIRECTORY "${ROOT}"
    BYPRODUCTS "${SESSION}" "${CMAKE_BINARY_DIR}/coset"
    VERBATIM)
set(FEATURES "${CMAKE_BINARY_DIR}/libCosetFeatures.so")
# Avoid silently picking up a worker left by a previous per-user install
# if this build was configured with system TeX only.
set(COSET_PAGE_ENGINE "${ROOT}/typeset/.build/native/coset-tex" CACHE FILEPATH "Built Coset page worker")
if(EXISTS "${COSET_PAGE_ENGINE}")
    list(APPEND SWIFT_OPTIONS -Xswiftc -DCOSET_PAGE_WORKER)
endif()
add_custom_target(coset-swift
    # A Git pull can change only the submodule pin without rerunning CMake.
    COMMAND "${Python3_EXECUTABLE}" -B "${ROOT}/scripts/typeset.py"
    COMMAND "${SWIFT}" build -c release -j 3 --product CosetFeatures --disable-automatic-resolution
            --scratch-path "${ROOT}/.build/${BUILD_KIND}" -Xlinker "-L${CMAKE_BINARY_DIR}" ${SWIFT_OPTIONS}
    COMMAND "${CMAKE_COMMAND}" -E copy_if_different "${ROOT}/.build/${BUILD_KIND}/release/libCosetFeatures.so" "${FEATURES}"
    WORKING_DIRECTORY "${ROOT}"
    BYPRODUCTS "${FEATURES}"
    VERBATIM)
add_dependencies(coset-swift coset-rust)
set(CMAKE_INSTALL_RPATH "$ORIGIN")
set(CMAKE_BUILD_RPATH_USE_ORIGIN TRUE)
add_executable(coset-tex-run "${ROOT}/typeset/Sources/TeXRunner/main.cpp")
target_link_libraries(coset-tex-run PRIVATE PkgConfig::SECCOMP)

# A worker is optional. Its saved state must still pass the page and
# whole-document checks against the installed TeX distribution.
if(EXISTS "${COSET_PAGE_ENGINE}")
    get_filename_component(ENGINE_DIR "${COSET_PAGE_ENGINE}" DIRECTORY)
    add_custom_target(coset-worker
        COMMAND "${CMAKE_COMMAND}" -E copy_if_different "${COSET_PAGE_ENGINE}" "${CMAKE_BINARY_DIR}/coset-tex"
        BYPRODUCTS "${CMAKE_BINARY_DIR}/coset-tex" VERBATIM)
    add_dependencies(coset-tex-run coset-worker)
else()
    message(STATUS "Using system TeX preview and read-ahead without the optional page checkpoint worker")
    file(REMOVE "${CMAKE_BINARY_DIR}/coset-tex")
endif()

add_custom_target(coset-example
    COMMAND "${CMAKE_COMMAND}" -E copy_directory "${ROOT}/demo" "${CMAKE_BINARY_DIR}/Example"
    VERBATIM)
include(src/desktop.cmake)
target_sources(coset-ui PRIVATE src/portal.cpp src/fileio.cpp)
target_compile_options(coset-ui PRIVATE -Wall -Wextra -Wpedantic)
target_link_libraries(coset-ui PUBLIC
    Qt6::DBus PkgConfig::POPPLER
    "${FEATURES}" "${SESSION}" ${CMAKE_DL_LIBS})
add_dependencies(coset-ui coset-example coset-swift coset-tex-run)

include("${ROOT}/brand/Icons.cmake")
add_executable(coset-linux src/main.cpp)
coset_window_icon(coset-linux)
target_link_libraries(coset-linux PRIVATE coset-ui)
include(src/updates.cmake)
target_compile_definitions(coset-linux PRIVATE COSET_VERSION="${COSET_VERSION}")
include(CTest)
if(BUILD_TESTING)
    find_package(Qt6 6.4 REQUIRED COMPONENTS Test)
    coset_update_checks()
    coset_desktop_checks(coset-linux)
    add_dependencies(coset-check coset-update-check)
    add_test(NAME portals COMMAND /usr/bin/python3 -B "${CMAKE_CURRENT_SOURCE_DIR}/tests/portal.py" $<TARGET_FILE:coset-check>)
endif()

if(COSET_LOOPBACK_TESTS)
    # Test clients use an in-memory account and may only contact loopback.
    return()
endif()
install(DIRECTORY "${ROOT}/demo/" DESTINATION libexec/coset/Example)
install(FILES "${FEATURES}" "${SESSION}" DESTINATION libexec/coset)
find_program(READELF readelf REQUIRED)
configure_file(InstallRuntime.cmake.in InstallRuntime.cmake @ONLY)
install(SCRIPT "${CMAKE_BINARY_DIR}/InstallRuntime.cmake")

# Keep notices for the same locked set as the binary, including Linux-only
# dependencies. This step uses Cargo's on-disk checkout and works offline.
if(CMAKE_SYSTEM_PROCESSOR MATCHES "^(aarch64|arm64)$")
    set(TRIPLE "aarch64-unknown-linux-gnu")
elseif(CMAKE_SYSTEM_PROCESSOR MATCHES "^(x86_64|amd64)$")
    set(TRIPLE "x86_64-unknown-linux-gnu")
else()
    message(FATAL_ERROR "Unsupported Linux desktop architecture")
endif()
set(NOTICES "${CMAKE_BINARY_DIR}/ThirdParty.txt")
add_custom_command(OUTPUT "${NOTICES}" COMMAND "${Python3_EXECUTABLE}" -B "${ROOT}/scripts/notices.py"
    --cargo "${CARGO}" --target "${TRIPLE}" --output "${NOTICES}"
    DEPENDS "${ROOT}/scripts/notices.py" "${ROOT}/Cargo.lock" coset-rust VERBATIM)
add_custom_target(coset-notices DEPENDS "${NOTICES}")
add_dependencies(coset-linux coset-notices)
install(FILES "${NOTICES}" DESTINATION share/doc/coset)
foreach(lib swift-crypto swift-asn1)
    set(checkout "${ROOT}/.build/${BUILD_KIND}/checkouts/${lib}")
    install(FILES "${checkout}/LICENSE.txt" "${checkout}/NOTICE.txt" DESTINATION "share/doc/coset/${lib}")
endforeach()
# Keep the GUI and its two helpers together. Nothing starts on login and
# the service and its CLI stay private to this build of Coset.
install(TARGETS coset-linux coset-tex-run RUNTIME DESTINATION libexec/coset)
install(PROGRAMS "${CMAKE_BINARY_DIR}/coset" DESTINATION libexec/coset)
if(TARGET coset-worker)
    install(PROGRAMS "${COSET_PAGE_ENGINE}" DESTINATION libexec/coset)
    install(DIRECTORY "${ENGINE_DIR}/Notices/" DESTINATION share/doc/coset/tex)
endif()
install(PROGRAMS coset-linux DESTINATION bin)
install(FILES studio.coset.linux.desktop DESTINATION share/applications)
install(FILES "${COSET_ICON_PNG}" DESTINATION share/icons/hicolor/128x128/apps
    RENAME studio.coset.linux.png)

# Packaging never uploads a release or signs an update feed.
set(CPACK_GENERATOR "DEB")
set(CPACK_PACKAGE_NAME "coset-linux")
set(CPACK_PACKAGE_VERSION "${DEB_VERSION}")
set(CPACK_PACKAGE_DESCRIPTION_SUMMARY "Coset collaborative LaTeX editor for Linux")
set(CPACK_PACKAGE_CONTACT "Coset developers")
set(CPACK_PACKAGING_INSTALL_PREFIX "/usr")
set(CPACK_DEBIAN_FILE_NAME DEB-DEFAULT)
set(CPACK_DEBIAN_PACKAGE_SECTION "editors")
set(CPACK_DEBIAN_PACKAGE_SHLIBDEPS ON)
set(CPACK_PRE_BUILD_SCRIPTS "${CMAKE_CURRENT_SOURCE_DIR}/QtDependencies.cmake")
set(CPACK_DEBIAN_PACKAGE_DEPENDS "qt6-qpa-plugins, qt6-wayland")
set(CPACK_DEBIAN_PACKAGE_RECOMMENDS "git, texlive-latex-base, texlive-latex-recommended, texlive-latex-extra, texlive-fonts-recommended, texlive-pictures, lmodern, cm-super, hunspell-en-us, gnome-keyring | org-freedesktop-secrets, xdg-desktop-portal")
set(CPACK_STRIP_FILES TRUE)
include(CPack)
