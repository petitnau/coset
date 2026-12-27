# Both Qt hosts compile the same desktop, including its feature and session bridges.
# Platform entry points add their own file handling and PDF handoff.
set(ui_sources
    desktop.h launch.h launch.cpp library.h library.cpp projects.cpp
    account.h account.cpp sharing.cpp settings.h
    window.h window.cpp ui.h controls.cpp symbol.cpp appearance.h appearance.cpp style.cpp
    support.h support.cpp preferences.h preferences.cpp

    features.cpp coset_features.h project.h project.cpp fileio.h files.h files.cpp
    branches.h branches.cpp
    gitpanel.h gitpanel.cpp merge.cpp compare.h compare.cpp
    changes.h changes.cpp external.h external.cpp
    history.h history.cpp timeline.cpp authors.cpp

    editor.h editor.cpp vim.h vim.cpp writing.h writing.cpp
    search.h search.cpp navigator.cpp
    review.h review.cpp notebook.h notebook.cpp
    reviewmarkup.h reviewmarkup.cpp roster.h roster.cpp

    typesetter.h typesetter.cpp buildlog.cpp preview.h preview.cpp
    reading.h reading.cpp papertext.h papertext.cpp pdfcheck.h pdfbackend.cpp
    output.h output.cpp
)
list(TRANSFORM ui_sources PREPEND "${CMAKE_CURRENT_LIST_DIR}/")
add_library(coset-ui STATIC ${ui_sources})
target_include_directories(coset-ui PUBLIC "${CMAKE_CURRENT_LIST_DIR}" "${ROOT}/desktop")
target_link_libraries(coset-ui PUBLIC Qt6::Widgets Qt6::Pdf Qt6::Concurrent Qt6::Network)

# Account and sharing checks use a separate QA build of both the service
# and the feature library. They must never connect to the production relay.
function(coset_desktop_checks app)
    set(tests "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/../tests")
    add_executable(coset-check "${tests}/workspace.cpp")
    target_link_libraries(coset-check PRIVATE coset-ui Qt6::Test)
    add_dependencies(coset-check ${app})
    add_test(NAME workspace COMMAND coset-check ${COSET_TEST_PLATFORM})
    set_tests_properties(workspace PROPERTIES ENVIRONMENT "QT_QPA_PLATFORM=offscreen;COSET_FIXTURE=${ROOT}/demo")
    if(COSET_LOOPBACK_TESTS)
        target_compile_definitions(coset-check PRIVATE COSET_QA)
        add_executable(coset-bridge "${tests}/bridge.cpp")
        target_link_libraries(coset-bridge PRIVATE coset-ui)
        add_executable(coset-library-check "${tests}/library.cpp" "${CMAKE_CURRENT_FUNCTION_LIST_DIR}/../assets.qrc")
        target_link_libraries(coset-library-check PRIVATE coset-ui Qt6::Test)
        add_dependencies(coset-library-check coset-bridge)
        add_test(NAME library COMMAND coset-library-check ${COSET_TEST_PLATFORM})
        set_tests_properties(library PROPERTIES ENVIRONMENT "QT_QPA_PLATFORM=offscreen")
    endif()
endfunction()
