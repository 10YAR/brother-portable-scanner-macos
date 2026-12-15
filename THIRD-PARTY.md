# Third-party acknowledgements

## Korben00/ds720d-macos

The experimental native engine (`Helper/novascan.m`) relies on the protocol
facts published in the interoperability notes of
[Korben00/ds720d-macos](https://github.com/Korben00/ds720d-macos)
(`docs/protocol.md`): the Novatek "NOVA" bridge command layout, the scanner
command sequence, the native scan window and the layout of the image data.
The command sequence in `novascan.m` follows that project's `src/engine.c`
and `src/packet.c`.

That project is distributed under the MIT License:

```
MIT License

Copyright (c) 2026 Korben

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

No Brother software, firmware or documentation is included in this repository.
