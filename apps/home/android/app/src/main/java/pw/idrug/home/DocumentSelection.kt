package pw.idrug.home

// A picker result may arrive after the router has advanced to another revision.
// Capture the exact export selected by the user; never substitute a newer one.
internal class DocumentSelection {
    private var selected:(()->ByteArray)?=null
    fun begin(source:()->ByteArray):Boolean {
        if(selected!=null)return false
        selected=source
        return true
    }
    fun take()=selected.also { selected=null }
}
