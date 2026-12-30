## Texts of ``ct``'s command line that are also printed elsewhere.
##
## The reference generator (``docs/book-isonim/scripts/extract_reference_specs.py``)
## reads them from here: string literals only, joined with ``&``.

const
  MonitorProcessesHelp* = "Uploads the process tree of the command to the CI " &
    "server, including each process's environment variables with their values."
    ## The help of ``--monitor-processes``, and what `ct ci` says when it is on.
