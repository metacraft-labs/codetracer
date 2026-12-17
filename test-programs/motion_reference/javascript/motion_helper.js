// The motion reference program's second file (corner case C11): a call that
// crosses files, so stepping into it must switch the editor's active file.

function helperScale(value) { // @m:helper_def
  const scaled = value * 4; // @m:helper_body
  return scaled; // @m:helper_return
}

module.exports = { helperScale };
