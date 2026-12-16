package com.limelight.nvstream;

public interface NvConnectionListener {
    void stageStarting(String stage);
    void stageComplete(String stage);
    void stageFailed(String stage, int portFlags, int errorCode);

    void connectionStarted();
    void connectionTerminated(int errorCode);
    void connectionStatusUpdate(int connectionStatus);

    void displayMessage(String message);
    void displayTransientMessage(String message);

    void setHdrMode(boolean enabled, byte[] hdrMetadata);
}
