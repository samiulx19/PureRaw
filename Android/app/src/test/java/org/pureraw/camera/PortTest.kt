package org.pureraw.camera

import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w390dp-h844dp-port-xhdpi")
class PortTest {
    private fun smoke() {
        val controller = Robolectric.buildActivity(MainActivity::class.java).setup()
        val activity = controller.get()
        assertNotNull(activity.window.decorView)
        looks.filter { it.asset != null }.forEach {
            assertEquals(431244, activity.tables.get(it)!!.size)
        }
        controller.pause().stop().destroy()
    }

    @Test fun launchPortrait() = smoke()

    @Test @Config(qualifiers = "w844dp-h390dp-land-xhdpi") fun launchLandscape() = smoke()
}
