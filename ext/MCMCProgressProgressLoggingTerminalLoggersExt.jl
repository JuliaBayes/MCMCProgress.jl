module MCMCProgressProgressLoggingTerminalLoggersExt

using MCMCProgress: MCMCProgress, ProgressLoggingBackend
using Logging: Logging
using LoggingExtras: EarlyFilteredLogger, TeeLogger
using ProgressLogging: ProgressLevel
using TerminalLoggers: TerminalLogger

is_progress_record(log) = log.level == ProgressLevel

# Take care of loggers that don't accept progress records by default (like terminal windows)
function MCMCProgress.with_backend_logger(f, ::ProgressLoggingBackend)
    current = Logging.current_logger()
    shows_progress = Logging.min_enabled_level(current) <= ProgressLevel
    shows_progress && return f()
    progress_records = EarlyFilteredLogger(is_progress_record, TerminalLogger())
    other_records = EarlyFilteredLogger(!is_progress_record, current)
    return Logging.with_logger(f, TeeLogger(progress_records, other_records))
end

end
