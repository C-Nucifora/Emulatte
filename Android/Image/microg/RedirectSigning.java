import com.android.tools.smali.dexlib2.DexFileFactory;
import com.android.tools.smali.dexlib2.Opcode;
import com.android.tools.smali.dexlib2.Opcodes;
import com.android.tools.smali.dexlib2.builder.MutableMethodImplementation;
import com.android.tools.smali.dexlib2.builder.instruction.BuilderInstruction35c;
import com.android.tools.smali.dexlib2.iface.ClassDef;
import com.android.tools.smali.dexlib2.iface.Method;
import com.android.tools.smali.dexlib2.iface.MethodImplementation;
import com.android.tools.smali.dexlib2.iface.instruction.formats.Instruction35c;
import com.android.tools.smali.dexlib2.immutable.ImmutableClassDef;
import com.android.tools.smali.dexlib2.immutable.ImmutableMethod;
import com.android.tools.smali.dexlib2.immutable.reference.ImmutableMethodReference;
import com.android.tools.smali.dexlib2.writer.io.FileDataStore;
import com.android.tools.smali.dexlib2.writer.pool.DexPool;

import java.io.File;
import java.util.ArrayList;
import java.util.List;

/**
 * Makes the same change as frameworks-base-microg.patch to the compiled PackageInfoUtils.
 * Copies that one class out of the stock services.jar, swaps one call and writes it to a new dex
 * together with MicrogSigning. Fails unless the stock class looks exactly as expected.
 *
 * <p>Usage: RedirectSigning.java stock-services.jar MicrogSigning.dex output.dex
 */
final class RedirectSigning {
    private static final String PACKAGE = "Lcom/android/server/pm/parsing/";
    private static final String TARGET = PACKAGE + "PackageInfoUtils;";
    private static final String HELPER = PACKAGE + "MicrogSigning;";
    private static final String ANDROID_PACKAGE = "Lcom/android/server/pm/pkg/AndroidPackage;";
    private static final String DETAILS = "Landroid/content/pm/SigningDetails;";
    private static final String OLD_CALL = ANDROID_PACKAGE + "->getSigningDetails()" + DETAILS;

    private static int swapped;

    public static void main(String[] args) throws Exception {
        // Version 039 has no shared container. ART 17 loads it beside the stock 041 container.
        Opcodes opcodes = Opcodes.forDexVersion(39);
        List<ClassDef> found = classes(args[0], TARGET);
        List<ClassDef> helper = classes(args[1], null);
        if (found.size() != 1 || !classes(args[0], HELPER).isEmpty()) {
            throw new IllegalStateException("expected one stock " + TARGET + " and no " + HELPER);
        }
        if (helper.size() != 1 || !helper.get(0).getType().equals(HELPER)) {
            throw new IllegalStateException("expected only " + HELPER + " in " + args[1]);
        }

        ClassDef stock = found.get(0);
        List<Method> methods = new ArrayList<>();
        for (Method method : stock.getMethods()) {
            methods.add(redirect(method));
        }
        if (swapped != 1) {
            throw new IllegalStateException("expected one signer lookup, found " + swapped);
        }

        DexPool pool = new DexPool(opcodes);
        pool.internClass(new ImmutableClassDef(stock.getType(), stock.getAccessFlags(),
                stock.getSuperclass(), stock.getInterfaces(), stock.getSourceFile(),
                stock.getAnnotations(), stock.getFields(), methods));
        pool.internClass(helper.get(0));
        pool.writeTo(new FileDataStore(new File(args[2])));
    }

    private static List<ClassDef> classes(String path, String type) throws Exception {
        List<ClassDef> result = new ArrayList<>();
        var container = DexFileFactory.loadDexContainer(new File(path), null);
        for (String name : container.getDexEntryNames()) {
            for (ClassDef def : container.getEntry(name).getDexFile().getClasses()) {
                if (type == null || def.getType().equals(type)) {
                    result.add(def);
                }
            }
        }
        return result;
    }

    private static Method redirect(Method method) {
        MethodImplementation body = method.getImplementation();
        if (body == null) {
            return method;
        }
        MutableMethodImplementation changed = null;
        int index = 0;
        for (var instruction : body.getInstructions()) {
            if (instruction instanceof Instruction35c call
                    && call.getReference().toString().equals(OLD_CALL)) {
                if (call.getOpcode() != Opcode.INVOKE_INTERFACE || call.getRegisterCount() != 1
                        || !method.getName().equals("generateWithComponents")) {
                    throw new IllegalStateException("unexpected signer lookup in " + method);
                }
                changed = new MutableMethodImplementation(body);
                // Same register in, same type out, so nothing around the call has to move.
                changed.replaceInstruction(index, new BuilderInstruction35c(Opcode.INVOKE_STATIC,
                        1, call.getRegisterC(), 0, 0, 0, 0, new ImmutableMethodReference(HELPER,
                                "getReportedSigningDetails", List.of(ANDROID_PACKAGE), DETAILS)));
                swapped++;
            }
            index++;
        }
        if (changed == null) {
            return method;
        }
        return new ImmutableMethod(method.getDefiningClass(), method.getName(),
                method.getParameters(), method.getReturnType(), method.getAccessFlags(),
                method.getAnnotations(), method.getHiddenApiRestrictions(), changed);
    }
}
