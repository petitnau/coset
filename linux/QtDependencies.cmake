# Ubuntu 24.04's time_t transition renamed these Qt packages. They provide
# the unqualified names with exact versions. Ubuntu 26.04 uses those names
# directly. Keep each distribution's shlibs version constraint intact.
if(NOT CPACK_GENERATOR STREQUAL "DEB")
    return()
endif()
if(NOT IS_DIRECTORY "${CPACK_TEMPORARY_DIRECTORY}/usr/libexec/coset")
    message(FATAL_ERROR "Missing staged Coset installation")
endif()

set(overrides "")
foreach(component DBus Gui Network Widgets)
    string(TOLOWER "libqt6${component}6" package)
    execute_process(COMMAND dpkg-query -W "--showformat=\${Provides}" "${package}t64"
        RESULT_VARIABLE status OUTPUT_VARIABLE provides ERROR_QUIET)
    if(status EQUAL 0 AND provides MATCHES "(^|, )${package} \\(= ")
        execute_process(COMMAND dpkg-query --control-show "${package}t64" shlibs
            COMMAND_ERROR_IS_FATAL ANY OUTPUT_VARIABLE shlibs)
        string(REGEX MATCH "libQt6${component} 6 ${package}t64 \\(>= [^)]+\\)" rule "${shlibs}")
        if(NOT rule)
            message(FATAL_ERROR "Unexpected Qt shlibs rule for ${package}t64")
        endif()
        string(REPLACE "${package}t64" "${package}" rule "${rule}")
        string(APPEND overrides "${rule}\n")
    endif()
endforeach()
if(overrides)
    # CPackDeb runs dpkg-shlibdeps here and removes the temporary debian/
    # directory before producing the package. Only these four entries vary.
    file(WRITE "${CPACK_TEMPORARY_DIRECTORY}/debian/shlibs.local" "${overrides}")
endif()
