package pw.idrug.home;

import org.junit.Test;
import static org.junit.Assert.*;

public class RouterCatalogTest {
    @Test public void exactBoardPairsAndSearch() {
        assertEquals(19,RouterCatalog.ALL.stream().filter(p->p.lab).count());
        for(var p:RouterCatalog.ALL){
            assertSame(p,RouterCatalog.exact(p.board,p.model));
            assertFalse(RouterCatalog.matchesSelection(p.board+"x",p.board,p.model));
            assertNull(RouterCatalog.exact(p.board,p.model+"x"));
            assertNotEquals(0,RouterArtwork.resource(p.board));
        }
        assertEquals(1,RouterCatalog.search("AX80 EU","").size());
        assertEquals(1,RouterCatalog.search("AX80 RU","").size());
        assertTrue(RouterCatalog.search("AX3000T RD03v2","").isEmpty());
        assertTrue(RouterCatalog.search("MR80X v2","").isEmpty());
        assertFalse(RouterCatalog.legacy("cudy,wr3000h-v1","Cudy WR3000H v1"));
    }
}
