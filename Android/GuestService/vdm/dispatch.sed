/^        switch (op) {$/a\
            case "vdm.session", "vdm.frames" -> {\
                org.local.emulatte.guest.vdm.VdmSession.serve(\
                        mContext, request, new VdmChannel(mContext, in, out));\
                return true;\
            }
s@null /\* lab trace \*/@CaptureLog.sink()@
