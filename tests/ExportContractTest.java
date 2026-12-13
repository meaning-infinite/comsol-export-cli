import com.comsol.model.*;
import com.comsol.model.physics.*;
import java.lang.reflect.Proxy;
import java.nio.file.*;
import java.util.*;
import java.util.function.BiFunction;

/** Small contract tests. No COMSOL session or model files are opened. */
public class ExportContractTest {
    static void check(boolean ok, String label) {
        if (!ok) throw new AssertionError(label);
        System.out.println("PASS " + label);
    }

    static <T> T stub(Class<T> type, BiFunction<String,Object[],Object> query) {
        return type.cast(Proxy.newProxyInstance(type.getClassLoader(), new Class<?>[]{type},
                (proxy, method, args) -> query.apply(method.getName(), args == null ? new Object[0] : args)));
    }

    static StudyFeature step(String tag, boolean eigenOnly) {
        return stub(StudyFeature.class, (name, a) -> {
            if (name.equals("isActive")) return tag.equals(eigenOnly ? "eig" : "wave");
            if (name.equals("getType")) return tag.equals("wave") ? "Wavelength" : "Eigenfrequency";
            throw new UnsupportedOperationException(name);
        });
    }

    static SolverSequence sol(String tag) {
        return stub(SolverSequence.class, (name, a) -> {
            switch (name) {
                case "getSequenceType": return "SolverSequence";
                case "study": return tag.equals("other") ? "std2" : "std1";
                case "getType": return tag.equals("oldStore") ? "Eigenvalue" : "Stationary";
                case "isEmpty": return tag.equals("empty");
                case "getSize": return new int[]{12,2};
                case "feature":
                    if (a.length == 0) return stub(SolverFeatureList.class, (n,b) ->
                            tag.equals("oldStore") ? new String[0] : new String[]{"step"});
                    return stub(SolverFeature.class, (n,b) -> n.equals("getType") ? "StudyStep" :
                            (tag.equals("disabled") ? "eig" : "wave"));
                default: throw new UnsupportedOperationException(name);
            }
        });
    }

    static Model model(boolean eigenOnly) {
        String[] tags = {"active","disabled","other","oldStore","empty"};
        Study st = stub(Study.class, (name, a) -> {
            if (name.equals("getSolverSequences")) return new String[]{"active","disabled","oldStore","empty"};
            if (name.equals("feature") && a.length == 0) return stub(StudyFeatureList.class, (n,b) -> new String[]{"wave","eig"});
            return step((String)a[0], eigenOnly);
        });
        return stub(Model.class, (name, a) -> {
            if (name.equals("study")) return st;
            if (name.equals("sol") && a.length == 0) return stub(SolverSequenceList.class, (n,b) -> tags);
            return sol((String)a[0]);
        });
    }

    static void checkRecipeSelection(Path temp) {
        ExportDriver.Job root = new ExportDriver.Job();
        root.p = new LinkedHashMap<>();
        root.model = model(false);
        root.outdir = temp;
        root.blocks = 3;
        root.p.put("recipes", "2");
        for (int i = 1; i <= 2; i++) {
            String prefix = "recipe." + i + ".";
            root.p.put(prefix + "name", i == 1 ? "first" : "second");
            root.p.put(prefix + "outname", "sample");
            root.p.put(prefix + "blocks", i == 1 ? "2" : "1");
            root.p.put(prefix + "solscope", i == 1 ? "study" : "all");
            root.p.put(prefix + "chunk", i == 1 ? "4" : "7");
        }
        root.p.put("block.1.type", "global");
        root.p.put("block.2.type", "solverlog");
        root.p.put("block.3.type", "solverlog");
        List<ExportDriver.Job> parts = ExportDriver.recipeJobs(root);
        Set<Path> reserved = new HashSet<>();
        for (ExportDriver.Job part : parts) {
            part.study = "std1";
            part.sols = ExportDriver.listSols(part);
            ExportDriver.planRecipeOutputs(part, reserved);
        }
        ExportDriver.Job a = parts.get(0), b = parts.get(1);
        check(a.firstBlock == 1 && b.firstBlock == 3 && a.sols.size() == 1 && b.sols.size() == 4 &&
                ExportDriver.chunkSize(a) == 4 && ExportDriver.chunkSize(b) == 7,
                "one model uses independent solution scopes, chunk sizes and global block numbers per recipe");
        check(reserved.size() == 3 && reserved.contains(temp.resolve("sample_solverlog.txt")) &&
                b.expected.contains(temp.resolve("sample_second_solverlog.txt")), "overlapping recipes keep both flat outputs");
        root.blocks++;
        boolean rejected = false;
        try { ExportDriver.recipeJobs(root); } catch (ExportDriver.JobFailure expected) { rejected = true; }
        check(rejected, "a truncated multi-recipe specification fails before exporting");
    }

    // Ragged outer sweep, a working alias of its last point, and two genuinely separate solutions.
    static void checkSweep(Path temp) throws Exception {
        Map<String,Integer> counts = new LinkedHashMap<>();
        counts.put("working", 4);
        counts.put("outer", 4); // This count is valid only at the last point.
        counts.put("pointB", 3);
        counts.put("pointA", 2);
        counts.put("pointC", 4);
        counts.put("independent", 4);
        counts.put("differentGeometry", 4);
        String[] points = {"pointA", "pointB", "pointC"};
        StringBuilder xml = new StringBuilder("<Model><SolverSequenceList>");
        for (String tag : counts.keySet()) {
            String nativeId = Arrays.asList("outer","working","differentGeometry").contains(tag) ? "pointC" : tag;
            xml.append("<SolverSequence tag='").append(tag).append("'><solutionnative>/soldata/")
                    .append(nativeId).append("</solutionnative></SolverSequence>");
        }
        Path archive = temp.resolve("fixture.mph");
        try (var zip = new java.util.zip.ZipOutputStream(Files.newOutputStream(archive))) {
            zip.putNextEntry(new java.util.zip.ZipEntry("dmodel.xml"));
            zip.write(xml.append("</SolverSequenceList></Model>").toString().getBytes(java.nio.charset.StandardCharsets.UTF_8));
        }

        ExportDriver.Job j = new ExportDriver.Job();
        j.solutionFile = archive;
        j.study = "std1";
        j.p = Map.of("solscope", "all");
        j.model = stub(Model.class, (name, a) -> {
            if (name.equals("study")) return stub(Study.class, (n,b) -> counts.keySet().toArray(new String[0]));
            if (a.length == 0) return stub(SolverSequenceList.class, (n,b) -> counts.keySet().toArray(new String[0]));
            String tag = (String)a[0];
            return stub(SolverSequence.class, (n,b) -> {
                switch (n) {
                    case "study": return "std1";
                    case "isEmpty": return false;
                    case "getSequenceType": return tag.equals("outer") ? "Parametric" :
                            tag.startsWith("point") ? "ParametricStore" : "SolverSequence";
                    case "getSavePointTag": return tag.equals("differentGeometry") ? "geom2" : "geom1";
                    case "getSize":
                        if (tag.equals("outer")) throw new AssertionError("aggregate must never be counted as a leaf");
                        return new int[]{50, counts.get(tag)};
                    case "getSolutioninfo": return stub(SolutionInfo.class, (op, args) ->
                            op.equals("getOuterSolnum") ? new int[]{1,2,3} : points[(Integer)args[0]-1]);
                    default: throw new UnsupportedOperationException(n);
                }
            });
        });
        j.sols = ExportDriver.listSols(j);
        List<String> order = new ArrayList<>();
        for (ExportDriver.SolUse point : j.sols) order.add(point.tag + "/" + point.n + "/" + point.offset);
        check(order.equals(Arrays.asList("pointA/2/0","pointB/3/2","pointC/4/5","independent/4/9","differentGeometry/4/13")),
                "sweep uses stored points in outer order with local counts and keeps independent data and geometry");
        check(ExportDriver.selectedSolution(j,"outer").tag.equals("pointA") &&
                ExportDriver.selectedSolution(j,"working").tag.equals("pointC") &&
                Arrays.equals(ExportDriver.pickSol(j,"6"),new String[]{"pointC","1"}),
                "explicit aggregate/working tags and global field indices resolve to the correct stored solution");
    }

    // Match IntVolume on a geometry change: setting data clears the explicit domain.
    static class VolumeFixture {
        String[] expressions;
        int thickness, domain;
        boolean emptyVolume, lossless, ignoreSelection;
        int source = 1;

        NumericalFeature node() {
            return stub(NumericalFeature.class, (name, args) -> {
                switch (name) {
                    case "set":
                        if (args[0].equals("expr")) expressions = (String[])args[1];
                        if (args[0].equals("data")) {
                            thickness = Integer.parseInt(((String)args[1]).replace("dset_sol_h", ""));
                            domain = 0;
                        }
                        return null;
                    case "selection": return stub(LocalSelection.class, (op, a) -> {
                        if (op.equals("set")) { if (!ignoreSelection) domain = ((int[])a[0])[0]; return null; }
                        if (op.equals("entities")) return domain == 0 ? new int[0] : new int[]{domain};
                        throw new UnsupportedOperationException(op);
                    });
                    case "getReal":
                        double[][] values = new double[expressions.length][1];
                        for (int i = 0; i < expressions.length; i++) {
                            boolean lower = domain == 3;
                            double volume = domain == 0 || emptyVolume ? 0 : thickness * (lower ? 2 : 1);
                            // A wrong column or an expression for the unexcited S column must fail.
                            String t = source == 1 ? "ewfd.S21" : "ewfd.S12";
                            String r = source == 1 ? "ewfd.S11" : "ewfd.S22";
                            if (expressions[i].contains("ewfd.S")) {
                                String e = expressions[i];
                                if (e.equals("real("+r+")")) values[i][0] = .3;
                                else if (e.equals("imag("+r+")")) values[i][0] = .4;
                                else if (e.equals("real("+t+")")) values[i][0] = .0;
                                else if (e.equals("imag("+t+")")) values[i][0] = lossless ? 0 : -.6;
                                else if (e.equals("abs("+r+")^2")) values[i][0] = .25;
                                else if (e.equals("abs("+t+")^2")) values[i][0] = lossless ? 0 : .36;
                                else if (e.equals("if(abs("+r+")>0,arg("+r+"),0)")) values[i][0] = Math.atan2(.4,.3);
                                else if (e.equals("if(abs("+t+")>0,arg("+t+"),0)")) values[i][0] = lossless ? 0 : -Math.PI/2;
                                else throw new AssertionError("unexpected S expression: " + e);
                            }
                            switch (expressions[i]) {
                                case "L_ITO": values[i][0] = thickness; break;
                                case "ewfd.Pin": values[i][0] = 2; break;
                                case "1": values[i][0] = volume; break;
                                case "z/1[nm]": values[i][0] = volume * (lower ? -1 : 1) * (300 + thickness/2.0); break;
                                case "ewfd.Qh": values[i][0] = lossless ? 0 : volume * 1e-4; break;
                            }
                        }
                        return values;
                    default: throw new UnsupportedOperationException(name);
                }
            });
        }
    }

    // The tags deliberately do not match the port numbers. A disabled excited port is ignored.
    static Physics ports(Set<String> on, boolean sweep) {
        return stub(Physics.class, (name,args) -> {
            if (name.equals("isActive")) return true;
            if (name.equals("prop")) return stub(PhysicsProp.class, (n,b) -> sweep);
            if (!name.equals("feature")) throw new UnsupportedOperationException(name);
            if (args.length==0) return stub(PhysicsFeatureList.class, (n,b) ->
                    new String[]{"pc1","port1","other","port2","disabled"});
            String tag = (String)args[0];
            String port = tag.equals("port1") ? "2" : tag.equals("port2") ? "1" : "3";
            return stub(PhysicsFeature.class, (n,b) -> {
                if (n.equals("isActive")) return !tag.equals("disabled");
                if (n.equals("getType")) return tag.equals("pc1") ? "PeriodicCondition" : "Port";
                if (n.equals("getString") && b[0].equals("PortName")) return port;
                if (n.equals("getString") && b[0].equals("PortExcitation"))
                    return on.contains(port) || tag.equals("disabled") ? "on" : "off";
                throw new UnsupportedOperationException(n);
            });
        });
    }

    static void checkElectrodeSweep(Path temp) throws Exception {
        ExportDriver.Job j = new ExportDriver.Job();
        j.p = Map.of("block.1.type","bigtable");
        j.outdir = temp;
        j.outname = "electrodes";
        j.blocks = 1;
        for (String tag : List.of("h100","h200","h300")) {
            ExportDriver.SolUse u = new ExportDriver.SolUse();
            u.tag = tag; u.study = "std1"; u.n = 1; u.offset = j.sols.size();
            j.sols.add(u);
        }
        j.dataset = "dset_sol_h100";
        Map<String, VolumeFixture> nodes = new HashMap<>();
        Results results = stub(Results.class, (name, args) -> {
            if (name.equals("dataset")) {
                if (args.length == 0) return stub(DatasetFeatureList.class, (n,a) ->
                        n.equals("tags") ? new String[0] : null);
                return stub(DatasetFeature.class, (n,a) -> null);
            }
            if (name.equals("numerical")) {
                if (args.length == 0) return stub(NumericalFeatureList.class, (n,a) -> {
                    if (n.equals("tags")) return nodes.keySet().toArray(new String[0]);
                    nodes.put((String)a[0], new VolumeFixture());
                    return null;
                });
                return nodes.get(args[0]).node();
            }
            throw new UnsupportedOperationException(name);
        });
        Physics[] wave = {ports(Set.of("1"),false)};
        ModelNode component = stub(ModelNode.class, (name, args) -> {
            if (name.equals("physics")) return wave[0];
            if (args.length == 0) return stub(ComponentMaterialList.class, (n,a) -> new String[]{"mat8","mat9"});
            boolean active = args[0].equals("mat9");
            return stub(Material.class, (n,a) -> {
                if (n.equals("label")) return "ITO_" + args[0];
                if (n.equals("isActive")) return active;
                if (n.equals("selection")) return stub(XDLocalSelection.class, (m,b) ->
                        active ? new int[]{5,3} : new int[]{3,5,8});
                throw new UnsupportedOperationException(n);
            });
        });
        j.model = stub(Model.class, (name, args) -> {
            if (name.equals("result")) return results;
            if (name.equals("param")) return stub(ModelParam.class, (n,a) -> new String[]{"L_ITO"});
            if (name.equals("component")) return args.length > 0 ? component :
                    stub(ModelNodeList.class, (n,a) -> new String[]{"comp1"});
            throw new UnsupportedOperationException(name);
        });
        ExportDriver.exportBigTable(j, 1);
        List<String> lines = Files.readAllLines(temp.resolve("electrodes.csv"));
        List<String> cols = Arrays.asList(lines.get(0).split(","));
        check(cols.contains("phase_S21_rad") && cols.contains("S11_re") && !cols.contains("S12_re")
                && Double.parseDouble(lines.get(1).split(",")[cols.indexOf("excited_port")])==1,
                "forward bigtable retains S11 and S21");
        check(lines.size() == 4 && !lines.get(0).contains("_d8_") && !nodes.containsKey("bt_iv_1_8")
                && !lines.get(0).contains("_hole_"), "inactive ITO material never adds the air hole");
        for (int i = 1; i <= 3; i++) {
            String[] row = lines.get(i).split(",");
            check(Double.parseDouble(row[cols.indexOf("L_ITO_val")]) == i*100
                    && Math.abs(Double.parseDouble(row[cols.indexOf("Qrh_ITO_lower_d3_W")])-0.02*i) < 1e-12
                    && Math.abs(Double.parseDouble(row[cols.indexOf("Qrh_ITO_upper_d5_W")])-0.01*i) < 1e-12
                    && Math.abs(Double.parseDouble(row[cols.indexOf("A_ITO_total_pct")])-1.5*i) < 1e-12,
                    "each solution reselects both electrodes at " + i*100 + " nm");
        }
        wave[0] = ports(Set.of("2"),false);
        nodes.values().forEach(node -> node.source = 2);
        j.outname = "bottom";
        ExportDriver.exportBigTable(j,1);
        List<String> rev = Files.readAllLines(temp.resolve("bottom.csv"));
        List<String> keys = Arrays.asList(rev.get(0).split(","));
        String[] data = rev.get(1).split(",",-1);
        check(rev.size()==4 && !keys.contains("S11_re") && !keys.contains("S21_im")
                && keys.contains("phase_S12_rad") && keys.contains("phase_S22_rad")
                && Double.parseDouble(data[keys.indexOf("S12_im")])==-.6
                && Double.parseDouble(data[keys.indexOf("S22_re")])==.3
                && Double.parseDouble(data[keys.indexOf("T00")])==.36
                && Double.parseDouble(data[keys.indexOf("R00")])==.25
                && Double.parseDouble(data[keys.indexOf("excited_port")])==2
                && Math.abs(Double.parseDouble(data[keys.indexOf("phase_T_minus_R_rad")])
                        + Math.PI/2 + Math.atan2(.4,.3))<1e-12
                && j.details.stream().anyMatch(s -> s.contains("S12") && s.contains("S22")),
                "bottom excitation maps transmission to S12, reflection to S22 and preserves phase sign");
        j.outname = "ambiguous";
        for (Physics invalid : List.of(ports(Set.of(),false),ports(Set.of("1","2"),false),
                ports(Set.of("3"),false),ports(Set.of("2"),true))) {
            wave[0] = invalid;
            boolean refused = false;
            try { ExportDriver.exportBigTable(j,1); } catch (IllegalArgumentException expected) { refused=true; }
            check(refused && !Files.exists(temp.resolve("ambiguous.csv")), "ambiguous source cannot publish CSV");
        }
        wave[0] = ports(Set.of("2"),false);
        j.outname = "invalid";
        nodes.get("bt_iv_1_5").emptyVolume = true;
        boolean rejected = false;
        try { ExportDriver.exportBigTable(j, 1); }
        catch (IllegalStateException e) { rejected = e.getMessage().contains("h100") && e.getMessage().contains("吸收域 5"); }
        check(rejected && !Files.exists(temp.resolve("invalid.csv")), "empty volume cannot publish a false zero");
        nodes.get("bt_iv_1_5").emptyVolume = false;
        nodes.get("bt_iv_1_5").ignoreSelection = true;
        rejected = false;
        try { ExportDriver.exportBigTable(j, 1); }
        catch (IllegalStateException e) { rejected = e.getMessage().contains("实际选域"); }
        check(rejected && !Files.exists(temp.resolve("invalid.csv")), "selection readback must match the requested domain");
        nodes.get("bt_iv_1_5").ignoreSelection = false;
        nodes.values().forEach(node -> node.lossless = true);
        j.outname = "lossless";
        ExportDriver.exportBigTable(j, 1);
        String[] zero = Files.readAllLines(temp.resolve("lossless.csv")).get(1).split(",",-1);
        check(zero[keys.indexOf("phase_S12_rad")].isEmpty() && zero[keys.indexOf("phase_T_minus_R_rad")].isEmpty()
                && zero[keys.indexOf("abs_phase_T_minus_R_rad")].isEmpty()
                && !zero[keys.indexOf("phase_S22_rad")].isEmpty(),"zero reverse transmission leaves undefined phases blank");
        check(Files.readAllLines(temp.resolve("lossless.csv")).size() == 4
                && j.details.stream().filter(s -> s.contains("整组为零")).count() == 3,
                "zero heat over positive volumes is retained and reported per solution");
    }

    static void checkSolverHistory(Path temp) throws Exception {
        ExportDriver.Job j = new ExportDriver.Job();
        j.jobDir = temp;
        j.outdir = temp;
        j.outname = "sample";
        j.study = "studyA";
        j.p = new HashMap<>();
        j.p.put("solscope", "all");
        j.p.put("block.1.type", "solverlog");
        j.p.put("block.1.name", "timing");
        j.blocks = 1;
        Study study = stub(Study.class, (n, a) -> {
            switch (n) {
                case "label": return "A";
                case "getLastComputationTime": return 1234L;
                case "getLastComputationDate": return 1696063196661L;
                case "getLastComputationVersion": return "fixture version";
                default: throw new UnsupportedOperationException(n);
            }
        });
        j.model = stub(Model.class, (n, a) -> {
            switch (n) {
                case "study": return a.length > 0 ? study : stub(StudyList.class, (m, b) -> new String[]{"studyA"});
                case "sol": return stub(SolverSequenceList.class, (m, b) -> new String[0]);
                case "batch": return stub(BatchList.class, (m, b) -> new String[0]);
                default: throw new UnsupportedOperationException(n);
            }
        });
        // A file found next to a pure export does not establish that it belongs to the model.
        Path raw = temp.resolve("solve.log");
        byte[] original = "Solver\r\n时间 1.234 s\r\n".getBytes(java.nio.charset.StandardCharsets.UTF_16LE);
        Files.write(raw, original);
        Path report = temp.resolve("sample_timing.txt");
        boolean missing = false;
        try { ExportDriver.exportSolverLog(j, 1); }
        catch (ExportDriver.JobFailure e) { missing = e.code == 4 && e.getMessage().contains("没有保存"); }
        check(missing && !Files.exists(report), "no model messages or bound batch log fails without an empty report");
        j.batchLog = raw;  // The caller established the completed batch job.
        ExportDriver.planArtifacts(j);
        ExportDriver.exportSolverLog(j, 1);
        check(Files.readString(report).contains("上次计算耗时 1.234 s")
                && Arrays.equals(original, Files.readAllBytes(temp.resolve("sample_timing_batch.log")))
                && j.artifacts.keySet().equals(j.expected), "study timing and exact batch log bytes match the planned custom names");
    }

    public static void main(String[] args) throws Exception {
        ExportDriver.Job j = new ExportDriver.Job();
        j.p = new LinkedHashMap<>();
        j.model = model(false);
        j.study = "std1";
        j.sols = ExportDriver.listSols(j);
        check(j.sols.size() == 1 && j.sols.get(0).tag.equals("active"), "study excludes disabled, foreign and empty solutions");
        check(!ExportDriver.activeSequence(model(true),"std1","active"), "disabled wave sequence is excluded when eigenfrequency is enabled");
        j.p.put("solscope","all");
        j.sols = ExportDriver.listSols(j);
        check(j.sols.size()==4 && j.sols.get(2).study.equals("std2"), "explicit all includes other studies, excludes empty solutions");
        check(Arrays.equals(ExportDriver.pickSol(j,"5"),new String[]{"other","1"}), "global field index maps to the correct local solution");
        check(Double.isNaN(ExportDriver.normalizedAbsorption(3,0)) && ExportDriver.normalizedAbsorption(0.25,1)==25,
              "zero incident power yields undefined percentage");
        j.outdir=Files.createTempDirectory("TEMP_comsol_contract_");
        try {
            checkSweep(j.outdir);
            checkElectrodeSweep(j.outdir);
            checkSolverHistory(j.outdir);
            checkRecipeSelection(j.outdir);
            Path file=j.outdir.resolve("rows.csv");
            try (ExportDriver.CsvStream csv=new ExportDriver.CsvStream(j,file,new String[]{"value","Pin_W","A_pct","lambda_nm"})) {
                double[] row={1.000000000000001,0,Double.NaN,866.000000000001};
                csv.row(row,j.sols.get(0),1,new double[0],0);
                csv.row(row,j.sols.get(2),2,new double[0],0);
                csv.commit();
            }
            List<String> lines=Files.readAllLines(file);
            check(lines.size()==3 && lines.get(1).contains("1.000000000000001,0.0,,866.000000000001") &&
                  lines.get(2).endsWith("std2,other,2,6"), "duplicate values retain precision, undefined percentage and original IDs across gaps");
            boolean rejected=false;
            try { ExportDriver.requireNoLoss(j,1,1); } catch (IllegalStateException expected) { rejected=true; }
            check(rejected,"nonfinite rows fail by default");
            j.p.put("block.1.allownan","1");
            ExportDriver.requireNoLoss(j,1,1);
            check(!j.details.isEmpty(),"explicit Allownan records omitted count");
            j.blocks=1; j.outname="test";
            j.p.put("block.1.type","eigenslice"); j.p.put("block.1.maxmodes","1"); j.p.put("block.1.planes","xy|yz");
            ExportDriver.planArtifacts(j);
            check(j.expected.size()==8, "every requested mode and plane is accounted for");
            j.jobDir=j.outdir;
            j.p.put("resultdir",j.outdir.toString());
            Path first=j.expected.iterator().next();
            Files.write(first,new byte[]{1});
            ExportDriver.record(j,first,"first completed plane");
            ExportDriver.writeManifest(j,4,"slice interrupted");
            String report=Files.readString(j.outdir.resolve("EXPORT_MANIFEST.md"));
            check(report.lines().filter(line -> line.startsWith("- 缺件 ")).count()==7 &&
                  report.contains("first completed plane"), "partial slice block reports completed plane and all seven missing files");
        } finally { ExportDriver.deleteTree(j.outdir); }
    }
}
