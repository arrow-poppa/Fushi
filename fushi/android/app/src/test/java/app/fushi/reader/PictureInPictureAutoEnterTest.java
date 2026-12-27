package app.fushi.reader;

import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;

import org.junit.Test;

/** When leaving the app opens the window from {@code onUserLeaveHint}. */
public class PictureInPictureAutoEnterTest {
    private static boolean enters(int sdkInt, boolean armed, boolean supported, boolean active) {
        return PictureInPictureChannelHandler.entersOnUserLeave(sdkInt, armed, supported, active);
    }

    @Test
    public void onlyBelowApi31WhereTheSystemDoesNotDoItItself() {
        assertTrue(enters(26, true, true, false));
        assertTrue(enters(30, true, true, false));
        assertFalse(enters(31, true, true, false));
        assertFalse(enters(36, true, true, false));
    }

    @Test
    public void onlyWhileArmedSupportedAndNotOpenYet() {
        assertFalse(enters(30, false, true, false));
        assertFalse(enters(30, true, false, false));
        assertFalse(enters(30, true, true, true));
    }
}
