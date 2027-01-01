package pw.idrug.home;

import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;

public final class RouterCatalogHostTest {
    private static void must(boolean condition,String message) {
        if(!condition) throw new AssertionError(message);
    }
    private static RouterCatalog.Profile one(String query) {
        List<RouterCatalog.Profile> rows=RouterCatalog.search(query,"");
        must(rows.size()==1,"ambiguous search "+query+" -> "+rows.size());
        return rows.get(0);
    }
    public static void verify() {
        must(RouterCatalog.ALL.size()==20,"19 images + separate legacy");
        must(RouterCatalog.ALL.stream().filter(p->p.lab).count()==19,"firmware count");
        must(RouterCatalog.ALL.stream().filter(p->p.legacyPackage).count()==2,"legacy count");
        HashSet<String> seen=new HashSet<>();
        HashSet<String> names=new HashSet<>();
        for(var p:RouterCatalog.ALL){
            must(seen.add(p.board),"duplicate board");
            must(RouterCatalog.exact(p.board,p.model)==p,"exact match");
            must(RouterCatalog.exact(p.board,p.model+" different")==null,"reject wrong model");
            must(!RouterCatalog.matchesSelection("different",p.board,p.model),"reject selection mismatch");
            must(RouterCatalog.matchesSelection("",p.board,p.model),"auto detection");
            if(p.lab) {
                must(!p.image.isEmpty() && p.sha256.matches("[0-9a-f]{64}") && p.imageBytes>0,"artifact metadata");
                must(names.add(p.image),"distinct image");
            } else must(p.board.endsWith("-ubootmod") && p.image.isEmpty() && p.sha256.isEmpty(),"legacy is not an image");
        }
        must(one("AX80 EU").board.equals("tplink,archer-ax80-v1-eu"),"EU only");
        must(one("Archer AX80 RU").board.equals("tplink,archer-ax80-v1"),"RU only");
        must(!one("AX80 EU").art.equals(one("Archer AX80 RU").art),"distinct art");
        must(one("AX3000T RD23").board.equals("xiaomi,mi-router-ax3000t"),"MTK only");
        must(RouterCatalog.search("AX3000T RD03v2","").isEmpty(),"Qualcomm excluded");
        must(RouterCatalog.search("Xiaomi Qualcomm","").isEmpty(),"reject unsupported SoC");
        must(RouterCatalog.search("MR80X v2","").isEmpty(),"unsupported Mercusys");
        must(one("MR80X EU v3").board.equals("mercusys,mr80x-v3"),"MR80X v3");
        must(one("WR3000S ubootmod").legacyPackage && !one("WR3000S ubootmod").lab,"stock versus ubootmod");
        must(RouterCatalog.search("AX6000","Xiaomi").size()==1,"brand filter");
        must(RouterCatalog.search("КИНЕТИК","").size()==3,"Russian search");
        must(!RouterCatalog.matchesSelection("", "unknown,board","Cudy WR3000S v1"),"unknown board");
        must(!RouterCatalog.legacy("cudy,wr3000h-v1","Cudy WR3000H v1"),"no broadening production packages");
        must(RouterCatalog.find(null)==null,"no board");
    }
    public static void main(String[] args) { verify();System.out.println("PASS: exact 19 images + legacy, all immutable metadata, brand/revision searches, mismatch/unknown and Cudy package restrictions."); }
}
