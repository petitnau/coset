# One release verifier, download UI and offline test suite for the Qt hosts.
# Use the same public release identity as Sparkle. A feed cannot supply a key.
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${ROOT}/mac/Info.plist")
file(READ "${ROOT}/mac/Info.plist" COSET_APP_INFO)
string(REGEX MATCH "<key>SUPublicEDKey</key>[ \n\t]*<string>([A-Za-z0-9+/]+=)</string>" _ "${COSET_APP_INFO}")
set(COSET_RELEASE_KEY "${CMAKE_MATCH_1}")
string(LENGTH "${COSET_RELEASE_KEY}" COSET_KEY_LENGTH)
if(NOT COSET_KEY_LENGTH EQUAL 44)
    message(FATAL_ERROR "Missing Coset update verification key")
endif()
# Reject a stale, conflicting Windows cache instead of silently changing trust.
if(WIN32 AND COSET_WINDOWS_RELEASE_KEY AND NOT COSET_WINDOWS_RELEASE_KEY STREQUAL COSET_RELEASE_KEY)
    message(FATAL_ERROR "The Windows verification key differs from the release identity")
endif()
find_package(OpenSSL 3 REQUIRED COMPONENTS Crypto)
add_library(coset-updates STATIC
    "${CMAKE_CURRENT_LIST_DIR}/updates.cpp" "${CMAKE_CURRENT_LIST_DIR}/updates.h"
    "${CMAKE_CURRENT_LIST_DIR}/updatefeed.cpp" "${CMAKE_CURRENT_LIST_DIR}/updatefeed.h")
target_include_directories(coset-updates PUBLIC "${CMAKE_CURRENT_LIST_DIR}")
target_link_libraries(coset-updates PRIVATE Qt6::Widgets Qt6::Network OpenSSL::Crypto)
target_compile_definitions(coset-updates PRIVATE
    COSET_VERSION="${COSET_VERSION}" COSET_RELEASE_KEY="${COSET_RELEASE_KEY}")
if(COSET_LOOPBACK_TESTS)
    target_compile_definitions(coset-updates PRIVATE COSET_QA)
endif()
if(MSVC)
    target_compile_options(coset-updates PUBLIC /utf-8 /permissive-)
else()
    target_compile_options(coset-updates PRIVATE -Wall -Wextra -Wpedantic)
endif()
target_link_libraries(coset-ui PUBLIC coset-updates)
target_compile_definitions(coset-ui PRIVATE COSET_VERSION="${COSET_VERSION}")

function(coset_update_checks)
    add_executable(coset-update-check "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/../tests/updates.cpp")
    target_link_libraries(coset-update-check PRIVATE coset-updates Qt6::Test Qt6::Widgets Qt6::Network OpenSSL::Crypto)
    add_test(NAME updates COMMAND coset-update-check ${COSET_TEST_PLATFORM})
    set_tests_properties(updates PROPERTIES ENVIRONMENT "QT_QPA_PLATFORM=offscreen")
endfunction()
